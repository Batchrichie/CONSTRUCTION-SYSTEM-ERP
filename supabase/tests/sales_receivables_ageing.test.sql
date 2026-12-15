BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(12);

INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
VALUES
 ('91000000-0000-4000-8000-000000000151','authenticated','authenticated','phase871-owner@example.test','',now(),'{}','{}'),
 ('91000000-0000-4000-8000-000000000152','authenticated','authenticated','phase871-viewer@example.test','',now(),'{}','{}');

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES('92000000-0000-4000-8000-000000000151','Phase 8.7 Ageing Test Ltd','Phase 8.7 Ageing Test','GHS','GH','91000000-0000-4000-8000-000000000151');
SELECT private.seed_default_chart_of_accounts('92000000-0000-4000-8000-000000000151');

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '92000000-0000-4000-8000-000000000151',u.user_id,r.id,'active',now()
FROM (VALUES
 ('91000000-0000-4000-8000-000000000151'::uuid,'owner'),
 ('91000000-0000-4000-8000-000000000152'::uuid,'viewer')
) u(user_id,role_code)
JOIN public.roles r ON r.code=u.role_code;

INSERT INTO public.business_parties(id,company_id,party_code,legal_name,is_customer,status,created_by)
VALUES('93000000-0000-4000-8000-000000000151','92000000-0000-4000-8000-000000000151','AR871-C1','Ageing Test Customer',true,'active','91000000-0000-4000-8000-000000000151');

INSERT INTO public.fiscal_years(id,company_id,year_code,start_date,end_date,status,created_by)
VALUES('94000000-0000-4000-8000-000000000151','92000000-0000-4000-8000-000000000151','FY2026','2026-01-01','2026-12-31','open','91000000-0000-4000-8000-000000000151');
INSERT INTO public.accounting_periods(id,company_id,fiscal_year_id,period_number,period_name,start_date,end_date,status)
VALUES('95000000-0000-4000-8000-000000000151','92000000-0000-4000-8000-000000000151','94000000-0000-4000-8000-000000000151',1,'FY2026','2026-01-01','2026-12-31','open');

INSERT INTO public.sales_invoices(id,company_id,invoice_number,customer_party_id,title,invoice_date,due_date,currency_code,created_by)
VALUES
 ('96000000-0000-4000-8000-000000000151','92000000-0000-4000-8000-000000000151','AR871-001','93000000-0000-4000-8000-000000000151','Not yet due','2026-06-01','2026-12-31','GHS','91000000-0000-4000-8000-000000000151'),
 ('96000000-0000-4000-8000-000000000152','92000000-0000-4000-8000-000000000151','AR871-002','93000000-0000-4000-8000-000000000151','One to thirty days','2026-06-01','2026-12-01','GHS','91000000-0000-4000-8000-000000000151'),
 ('96000000-0000-4000-8000-000000000153','92000000-0000-4000-8000-000000000151','AR871-003','93000000-0000-4000-8000-000000000151','Thirty one to sixty days','2026-06-01','2026-11-15','GHS','91000000-0000-4000-8000-000000000151'),
 ('96000000-0000-4000-8000-000000000154','92000000-0000-4000-8000-000000000151','AR871-004','93000000-0000-4000-8000-000000000151','Sixty one to ninety days','2026-06-01','2026-10-15','GHS','91000000-0000-4000-8000-000000000151'),
 ('96000000-0000-4000-8000-000000000155','92000000-0000-4000-8000-000000000151','AR871-005','93000000-0000-4000-8000-000000000151','Over ninety days','2026-06-01','2026-08-01','GHS','91000000-0000-4000-8000-000000000151');

INSERT INTO public.sales_invoice_items(company_id,invoice_id,line_number,description,unit,quantity,unit_rate)
SELECT '92000000-0000-4000-8000-000000000151',id,1,'Construction work','item',1,100
FROM public.sales_invoices
WHERE company_id='92000000-0000-4000-8000-000000000151';

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000151',true);
SELECT public.issue_sales_invoice('92000000-0000-4000-8000-000000000151',id)
FROM public.sales_invoices
WHERE company_id='92000000-0000-4000-8000-000000000151'
ORDER BY invoice_number;

SELECT extensions.ok(
  has_function_privilege('authenticated','public.sales_receivables_ageing(uuid,date)','EXECUTE'),
  'authenticated users can call the permission-checked receivables ageing function'
);
SELECT extensions.is(
  (SELECT count(*)::integer FROM public.sales_receivables_ageing('92000000-0000-4000-8000-000000000151','2026-12-15')),
  5,
  'ageing report returns the five issued invoices at the selected cut-off'
);
SELECT extensions.is(
  (SELECT ageing_bucket FROM public.sales_receivables_ageing('92000000-0000-4000-8000-000000000151','2026-12-15') WHERE invoice_number='AR871-001'),
  'not_due'::text,
  'invoice due after the cut-off is classified as not due'
);
SELECT extensions.is(
  (SELECT ageing_bucket FROM public.sales_receivables_ageing('92000000-0000-4000-8000-000000000151','2026-12-15') WHERE invoice_number='AR871-002'),
  '1_30'::text,
  'invoice 1 to 30 days overdue is classified correctly'
);
SELECT extensions.is(
  (SELECT ageing_bucket FROM public.sales_receivables_ageing('92000000-0000-4000-8000-000000000151','2026-12-15') WHERE invoice_number='AR871-003'),
  '31_60'::text,
  'invoice 31 to 60 days overdue is classified correctly'
);
SELECT extensions.is(
  (SELECT ageing_bucket FROM public.sales_receivables_ageing('92000000-0000-4000-8000-000000000151','2026-12-15') WHERE invoice_number='AR871-004'),
  '61_90'::text,
  'invoice 61 to 90 days overdue is classified correctly'
);
SELECT extensions.is(
  (SELECT ageing_bucket FROM public.sales_receivables_ageing('92000000-0000-4000-8000-000000000151','2026-12-15') WHERE invoice_number='AR871-005'),
  'over_90'::text,
  'invoice over 90 days overdue is classified correctly'
);
SELECT extensions.is(
  (SELECT sum(outstanding_amount) FROM public.sales_receivables_ageing('92000000-0000-4000-8000-000000000151','2026-12-15')),
  500::numeric,
  'invoice outstanding amounts are reported without changing the ledger'
);
SELECT extensions.is(
  (SELECT sum(not_due_amount + days_1_30_amount + days_31_60_amount + days_61_90_amount + over_90_amount)
   FROM public.sales_receivables_ageing('92000000-0000-4000-8000-000000000151','2026-12-15')),
  500::numeric,
  'ageing bucket columns reconcile to total outstanding receivables'
);
SELECT extensions.throws_ok(
  $$ SELECT * FROM public.sales_receivables_ageing('92000000-0000-4000-8000-000000000151',NULL) $$,
  '22023',
  'Company and reporting date are required',
  'null reporting date is rejected'
);
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000152',true);
SELECT extensions.throws_ok(
  $$ SELECT * FROM public.sales_receivables_ageing('92000000-0000-4000-8000-000000000151','2026-12-15') $$,
  '42501',
  'You do not have permission to view complete customer receivables ageing for this company',
  'viewer without invoice-read permission cannot view receivables ageing'
);
RESET ROLE;

SELECT set_config('request.jwt.claim.sub','',true);
SELECT extensions.throws_ok(
  $ SELECT * FROM public.sales_receivables_ageing('92000000-0000-4000-8000-000000000151','2026-12-15') $,
  '28000',
  'Authentication is required',
  'anonymous execution is rejected'
);
SELECT * FROM extensions.finish();
ROLLBACK;
