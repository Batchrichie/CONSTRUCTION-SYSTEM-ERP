BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(17);

INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
VALUES
 ('91000000-0000-4000-8000-000000000087','authenticated','authenticated','phase863-accountant@example.test','',now(),'{}','{}'),
 ('91000000-0000-4000-8000-000000000088','authenticated','authenticated','phase863-viewer@example.test','',now(),'{}','{}');

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES('92000000-0000-4000-8000-000000000087','Phase 8.6.3 Test Ltd','Phase 8.6.3 Test','GHS','GH','91000000-0000-4000-8000-000000000087');
SELECT private.seed_default_chart_of_accounts('92000000-0000-4000-8000-000000000087');

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '92000000-0000-4000-8000-000000000087',u.user_id,r.id,'active',now()
FROM (VALUES
 ('91000000-0000-4000-8000-000000000087'::uuid,'accountant'),
 ('91000000-0000-4000-8000-000000000088'::uuid,'viewer')
) u(user_id,role_code) JOIN public.roles r ON r.code=u.role_code;

INSERT INTO public.business_parties(id,company_id,party_code,legal_name,is_customer,status,created_by)
VALUES('93000000-0000-4000-8000-000000000087','92000000-0000-4000-8000-000000000087','T863-C1','Credit Application Customer',true,'active','91000000-0000-4000-8000-000000000087');

INSERT INTO public.fiscal_years(id,company_id,year_code,start_date,end_date,status,created_by)
VALUES('94000000-0000-4000-8000-000000000087','92000000-0000-4000-8000-000000000087','FY2026','2026-01-01','2026-12-31','open','91000000-0000-4000-8000-000000000087');
INSERT INTO public.accounting_periods(id,company_id,fiscal_year_id,period_number,period_name,start_date,end_date,status)
VALUES('95000000-0000-4000-8000-000000000087','92000000-0000-4000-8000-000000000087','94000000-0000-4000-8000-000000000087',1,'Full year','2026-01-01','2026-12-31','open');

INSERT INTO public.sales_invoices(id,company_id,customer_party_id,title,invoice_date,currency_code,tax_amount,created_by)
VALUES('96000000-0000-4000-8000-000000000087','92000000-0000-4000-8000-000000000087','93000000-0000-4000-8000-000000000087','Credit application invoice','2026-06-01','GHS',0,'91000000-0000-4000-8000-000000000087');
INSERT INTO public.sales_invoice_items(company_id,invoice_id,line_number,description,unit,quantity,unit_rate)
VALUES('92000000-0000-4000-8000-000000000087','96000000-0000-4000-8000-000000000087',1,'Construction work','item',1,100);

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000087',true);
SELECT public.issue_sales_invoice('92000000-0000-4000-8000-000000000087','96000000-0000-4000-8000-000000000087');

INSERT INTO public.sales_credit_notes(id,company_id,invoice_id,customer_party_id,credit_note_date,currency_code,reason,created_by)
VALUES('98000000-0000-4000-8000-000000000087','92000000-0000-4000-8000-000000000087','96000000-0000-4000-8000-000000000087','93000000-0000-4000-8000-000000000087','2026-06-10','GHS','Returned construction materials','91000000-0000-4000-8000-000000000087');
INSERT INTO public.sales_credit_note_items(company_id,credit_note_id,line_number,description,unit,quantity,unit_rate)
VALUES('92000000-0000-4000-8000-000000000087','98000000-0000-4000-8000-000000000087',1,'Returned materials','item',1,60);
SELECT public.issue_sales_credit_note('92000000-0000-4000-8000-000000000087','98000000-0000-4000-8000-000000000087');

SELECT extensions.ok(
 has_function_privilege('authenticated','public.allocate_sales_credit_note(uuid,uuid,numeric,text)','EXECUTE'),
 'authenticated users can call the controlled credit-note application RPC'
);
SELECT extensions.is(
 (SELECT unapplied_amount FROM public.sales_credit_note_balances WHERE credit_note_id='98000000-0000-4000-8000-000000000087'),
 60::numeric,'issued credit note starts with its full amount unapplied'
);
SELECT extensions.is(
 (SELECT net_receivable FROM public.sales_customer_receivable_balances
  WHERE company_id='92000000-0000-4000-8000-000000000087'
    AND customer_party_id='93000000-0000-4000-8000-000000000087' AND currency_code='GHS'),
 40::numeric,'unapplied credit note is treated as customer credit in net receivables'
);

SELECT extensions.is(
 public.allocate_sales_credit_note('92000000-0000-4000-8000-000000000087','98000000-0000-4000-8000-000000000087',20,'phase863-apply-001'),
 public.allocate_sales_credit_note('92000000-0000-4000-8000-000000000087','98000000-0000-4000-8000-000000000087',20,'phase863-apply-001'),
 'repeating the same application request returns the original allocation id'
);
SELECT extensions.lives_ok(
 $$ SELECT public.allocate_sales_credit_note('92000000-0000-4000-8000-000000000087',
      (SELECT id FROM public.sales_credit_notes WHERE company_id='92000000-0000-4000-8000-000000000087'),40,'phase863-apply-002') $$,
 'a credit note can be applied in multiple partial amounts'
);
SELECT extensions.is(
 (SELECT applied_credit_amount FROM public.sales_invoice_balances WHERE invoice_id='96000000-0000-4000-8000-000000000087'),
 60::numeric,'invoice balance includes all applied credit-note amounts'
);
SELECT extensions.is(
 (SELECT outstanding_amount FROM public.sales_invoice_balances WHERE invoice_id='96000000-0000-4000-8000-000000000087'),
 40::numeric,'credit-note applications reduce invoice outstanding without a second journal'
);
SELECT extensions.is(
 (SELECT unapplied_amount FROM public.sales_credit_note_balances WHERE credit_note_id='98000000-0000-4000-8000-000000000087'),
 0::numeric,'fully applied credit note has no unapplied balance'
);
SELECT extensions.is(
 (SELECT net_receivable FROM public.sales_customer_receivable_balances
  WHERE company_id='92000000-0000-4000-8000-000000000087'
    AND customer_party_id='93000000-0000-4000-8000-000000000087' AND currency_code='GHS'),
 40::numeric,'customer net receivable reconciles after full credit-note application'
);
SELECT extensions.throws_ok(
 $$ SELECT public.allocate_sales_credit_note('92000000-0000-4000-8000-000000000087',
      (SELECT id FROM public.sales_credit_notes WHERE company_id='92000000-0000-4000-8000-000000000087'),1,'phase863-apply-over') $$,
 '23514','Application exceeds the credit note unapplied balance',
 'application cannot exceed the credit note unallocated amount'
);
SELECT extensions.throws_ok(
 $$ SELECT public.allocate_sales_credit_note('92000000-0000-4000-8000-000000000087',
      (SELECT id FROM public.sales_credit_notes WHERE company_id='92000000-0000-4000-8000-000000000087'),-1,'phase863-apply-negative') $$,
 '22023','Credit-note application amount must be positive and contain no more than four decimal places',
 'negative applications are rejected'
);
SELECT extensions.throws_ok(
 $$ SELECT public.allocate_sales_credit_note('92000000-0000-4000-8000-000000000087',
      (SELECT id FROM public.sales_credit_notes WHERE company_id='92000000-0000-4000-8000-000000000087'),1,'phase863-apply-001') $$,
 '23505','Credit-note application key was already used with a different payload',
 'idempotency key cannot be reused with a different amount'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.journal_entries
  WHERE company_id='92000000-0000-4000-8000-000000000087'
    AND source_module='sales_credit_notes' AND source_type='credit_note_issue'),
 1,'credit-note applications do not create additional journals'
);
RESET ROLE;

SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000088',true);
SELECT extensions.throws_ok(
 $$ SELECT public.allocate_sales_credit_note('92000000-0000-4000-8000-000000000087',
      (SELECT id FROM public.sales_credit_notes WHERE company_id='92000000-0000-4000-8000-000000000087'),1,'phase863-viewer-apply') $$,
 '42501','You do not have permission to apply customer credit notes for this company',
 'viewer cannot apply credit notes'
);
RESET ROLE;

SELECT extensions.throws_ok(
 $$ UPDATE public.sales_credit_note_allocations SET amount=amount+1
    WHERE company_id='92000000-0000-4000-8000-000000000087' $$,
 '42501','Customer credit-note allocations are immutable',
 'credit-note allocation records cannot be edited'
);
SELECT extensions.throws_ok(
 $$ DELETE FROM public.sales_credit_note_allocations
    WHERE company_id='92000000-0000-4000-8000-000000000087' $$,
 '42501','Customer credit-note allocations are immutable',
 'credit-note allocation records cannot be deleted'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.sales_credit_note_allocations
  WHERE company_id='92000000-0000-4000-8000-000000000087'),
 2,'only the two valid partial applications were recorded'
);

SELECT * FROM extensions.finish();
ROLLBACK;
