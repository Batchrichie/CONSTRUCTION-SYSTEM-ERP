BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(16);

INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
VALUES
 ('91000000-0000-4000-8000-000000000171','authenticated','authenticated','phase873-owner@example.test','',now(),'{}','{}'),
 ('91000000-0000-4000-8000-000000000172','authenticated','authenticated','phase873-viewer@example.test','',now(),'{}','{}');

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES('92000000-0000-4000-8000-000000000171','Phase 8.7 Reconciliation Test Ltd','Phase 8.7 Reconciliation Test','GHS','GH','91000000-0000-4000-8000-000000000171');
SELECT private.seed_default_chart_of_accounts('92000000-0000-4000-8000-000000000171');

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '92000000-0000-4000-8000-000000000171',u.user_id,r.id,'active',now()
FROM (VALUES
 ('91000000-0000-4000-8000-000000000171'::uuid,'accountant'),
 ('91000000-0000-4000-8000-000000000172'::uuid,'viewer')
) u(user_id,role_code)
JOIN public.roles r ON r.code=u.role_code;

-- Use a deliberately restricted role: it has invoice-read access only, not the
-- receipt/credit-note permissions required for the complete customer report.
INSERT INTO public.roles(code,name,description)
VALUES('phase_8_8_limited_sales_viewer','Phase 8.8 Limited Sales Viewer','Test role with partial sales read access')
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.role_permissions(role_id,permission_id)
SELECT r.id,p.id
FROM public.roles r
JOIN public.permissions p ON p.code='sales_invoices.read'
WHERE r.code='phase_8_8_limited_sales_viewer'
ON CONFLICT DO NOTHING;

UPDATE public.company_memberships
SET role_id=(SELECT id FROM public.roles WHERE code='phase_8_8_limited_sales_viewer')
WHERE company_id='92000000-0000-4000-8000-000000000171'
  AND user_id='91000000-0000-4000-8000-000000000172';

INSERT INTO public.business_parties(id,company_id,party_code,legal_name,is_customer,status,created_by)
VALUES('93000000-0000-4000-8000-000000000171','92000000-0000-4000-8000-000000000171','AR873-C1','Reconciliation Test Customer',true,'active','91000000-0000-4000-8000-000000000171');

INSERT INTO public.fiscal_years(id,company_id,year_code,start_date,end_date,status,created_by)
VALUES('94000000-0000-4000-8000-000000000171','92000000-0000-4000-8000-000000000171','FY2026','2026-01-01','2026-12-31','open','91000000-0000-4000-8000-000000000171');
INSERT INTO public.accounting_periods(id,company_id,fiscal_year_id,period_number,period_name,start_date,end_date,status)
VALUES('95000000-0000-4000-8000-000000000171','92000000-0000-4000-8000-000000000171','94000000-0000-4000-8000-000000000171',1,'FY2026','2026-01-01','2026-12-31','open');

INSERT INTO public.sales_invoices(id,company_id,invoice_number,customer_party_id,title,invoice_date,due_date,currency_code,created_by)
VALUES
 ('96000000-0000-4000-8000-000000000171','92000000-0000-4000-8000-000000000171','AR873-001','93000000-0000-4000-8000-000000000171','Invoice one','2026-06-01','2026-12-31','GHS','91000000-0000-4000-8000-000000000171'),
 ('96000000-0000-4000-8000-000000000172','92000000-0000-4000-8000-000000000171','AR873-002','93000000-0000-4000-8000-000000000171','Invoice two','2026-06-01','2026-12-31','GHS','91000000-0000-4000-8000-000000000171'),
 ('96000000-0000-4000-8000-000000000173','92000000-0000-4000-8000-000000000171','AR873-003','93000000-0000-4000-8000-000000000171','Invoice three','2026-06-01','2026-12-31','GHS','91000000-0000-4000-8000-000000000171');

INSERT INTO public.sales_invoice_items(company_id,invoice_id,line_number,description,unit,quantity,unit_rate)
SELECT '92000000-0000-4000-8000-000000000171',id,1,'Construction work','item',1,100
FROM public.sales_invoices
WHERE company_id='92000000-0000-4000-8000-000000000171';

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000171',true);
SELECT public.issue_sales_invoice('92000000-0000-4000-8000-000000000171',id)
FROM public.sales_invoices
WHERE company_id='92000000-0000-4000-8000-000000000171'
ORDER BY invoice_number;

INSERT INTO public.sales_receipts(
  company_id,customer_party_id,receipt_date,currency_code,amount,
  payment_method,payment_account_id
)
SELECT
  '92000000-0000-4000-8000-000000000171',
  '93000000-0000-4000-8000-000000000171',
  '2026-12-15','GHS',75,'bank',a.id
FROM public.chart_of_accounts a
WHERE a.company_id='92000000-0000-4000-8000-000000000171'
  AND a.account_code='1120';
SELECT public.post_sales_receipt('92000000-0000-4000-8000-000000000171',id)
FROM public.sales_receipts
WHERE company_id='92000000-0000-4000-8000-000000000171';

SELECT extensions.ok(
  has_function_privilege('authenticated','public.sales_receivables_gl_reconciliation(uuid,date)','EXECUTE'),
  'authenticated users can call the permission-checked reconciliation function'
);
SELECT extensions.is(
  (SELECT subledger_balance FROM public.sales_receivables_gl_reconciliation('92000000-0000-4000-8000-000000000171','2026-12-15')),
  225::numeric,
  'subledger balance includes issued invoices less posted customer receipts'
);
SELECT extensions.is(
  (SELECT gl_balance FROM public.sales_receivables_gl_reconciliation('92000000-0000-4000-8000-000000000171','2026-12-15')),
  225::numeric,
  'general ledger balance uses posted Trade Receivables journal lines'
);
SELECT extensions.is(
  (SELECT difference FROM public.sales_receivables_gl_reconciliation('92000000-0000-4000-8000-000000000171','2026-12-15')),
  0::numeric,
  'subledger-to-general-ledger difference is zero'
);
SELECT extensions.ok(
  (SELECT is_reconciled FROM public.sales_receivables_gl_reconciliation('92000000-0000-4000-8000-000000000171','2026-12-15')),
  'matching balances are marked reconciled'
);
SELECT extensions.is(
  (SELECT subledger_balance FROM public.sales_receivables_gl_reconciliation('92000000-0000-4000-8000-000000000171','2026-12-14')),
  300::numeric,
  'historical cut-off excludes receipts posted after the reporting date'
);
SELECT extensions.is(
  (SELECT control_account_code FROM public.sales_receivables_gl_reconciliation('92000000-0000-4000-8000-000000000171','2026-12-15')),
  '1140'::text,
  'reconciliation identifies the Trade Receivables control account'
);
SELECT extensions.throws_ok(
  $$ SELECT * FROM public.sales_receivables_gl_reconciliation('92000000-0000-4000-8000-000000000171',NULL) $$,
  '22023',
  'Company and reporting date are required',
  'null reporting date is rejected'
);

SELECT extensions.is(
  (SELECT billed_sales FROM public.sales_customer_activity_report('92000000-0000-4000-8000-000000000171','2026-01-01','2026-12-15') WHERE customer_party_id='93000000-0000-4000-8000-000000000171'),
  300::numeric,
  'sales report includes issued invoice totals in the selected period'
);
SELECT extensions.is(
  (SELECT receipts_collected FROM public.sales_customer_activity_report('92000000-0000-4000-8000-000000000171','2026-01-01','2026-12-15') WHERE customer_party_id='93000000-0000-4000-8000-000000000171'),
  75::numeric,
  'sales report includes posted receipts in the selected period'
);
SELECT extensions.is(
  (SELECT outstanding_receivables FROM public.sales_customer_activity_report('92000000-0000-4000-8000-000000000171','2026-01-01','2026-12-15') WHERE customer_party_id='93000000-0000-4000-8000-000000000171'),
  225::numeric,
  'sales report outstanding balance agrees with receivables ageing at period end'
);
SELECT extensions.is(
  (SELECT currency_code FROM public.sales_customer_activity_report('92000000-0000-4000-8000-000000000171','2026-01-01','2026-12-15') WHERE customer_party_id='93000000-0000-4000-8000-000000000171'),
  'GHS'::char(3),
  'sales report preserves the customer transaction currency'
);
SELECT extensions.throws_ok(
  $q$ SELECT * FROM public.sales_customer_activity_report('92000000-0000-4000-8000-000000000171','2026-12-16','2026-12-01') $q$,
  '22023',
  'Company and a valid reporting date range are required',
  'reversed reporting date range is rejected'
);

RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000172',true);
SELECT extensions.throws_ok(
  $q$ SELECT * FROM public.sales_receivables_gl_reconciliation('92000000-0000-4000-8000-000000000171','2026-12-15') $q$,
  '42501',
  'You do not have permission to view complete receivables reconciliation for this company',
  'viewer without accounting read permission cannot access the reconciliation'
);
SELECT extensions.throws_ok(
  $q$ SELECT * FROM public.sales_customer_activity_report('92000000-0000-4000-8000-000000000171','2026-01-01','2026-12-15') $q$,
  '42501',
  'You do not have permission to view complete customer sales reporting for this company',
  'viewer without complete sales read permissions cannot access the sales report'
);
RESET ROLE;

SELECT set_config('request.jwt.claim.sub','',true);
SELECT extensions.throws_ok(
  $$ SELECT * FROM public.sales_receivables_gl_reconciliation('92000000-0000-4000-8000-000000000171','2026-12-15') $$,
  '28000',
  'Authentication is required',
  'anonymous execution is rejected'
);
SELECT * FROM extensions.finish();
ROLLBACK;
