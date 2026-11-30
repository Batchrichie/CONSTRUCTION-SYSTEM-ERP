BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(19);

INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
VALUES
 ('91000000-0000-4000-8000-000000000021','authenticated','authenticated','phase851-accountant@example.test','',now(),'{}','{}'),
 ('91000000-0000-4000-8000-000000000022','authenticated','authenticated','phase851-viewer@example.test','',now(),'{}','{}');

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES ('92000000-0000-4000-8000-000000000021','Phase 8.5 Test Ltd','Phase 8.5 Test','GHS','GH','91000000-0000-4000-8000-000000000021');
SELECT private.seed_default_chart_of_accounts('92000000-0000-4000-8000-000000000021');

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '92000000-0000-4000-8000-000000000021',u.user_id,r.id,'active',now()
FROM (VALUES
 ('91000000-0000-4000-8000-000000000021'::uuid,'accountant'),
 ('91000000-0000-4000-8000-000000000022'::uuid,'viewer')
) u(user_id,role_code)
JOIN public.roles r ON r.code=u.role_code;

INSERT INTO public.business_parties(id,company_id,party_code,legal_name,is_customer,is_supplier,status,created_by)
VALUES
 ('93000000-0000-4000-8000-000000000021','92000000-0000-4000-8000-000000000021','T851-CUST','Receipt Test Customer',true,false,'active','91000000-0000-4000-8000-000000000021'),
 ('93000000-0000-4000-8000-000000000022','92000000-0000-4000-8000-000000000021','T851-SUP','Receipt Test Supplier',false,true,'active','91000000-0000-4000-8000-000000000021');

SELECT ok(to_regclass('public.sales_receipts') IS NOT NULL,'customer receipt header table exists');
SELECT ok(to_regclass('public.sales_receipt_status_history') IS NOT NULL,'receipt status history table exists');
SELECT ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.sales_receipts'::regclass),'receipt headers have RLS enabled');
SELECT ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.sales_receipt_status_history'::regclass),'receipt history has RLS enabled');

INSERT INTO public.sales_receipts(
 company_id,customer_party_id,receipt_date,amount,payment_method,payment_account_id,created_by
)
SELECT '92000000-0000-4000-8000-000000000021',
 '93000000-0000-4000-8000-000000000021',date '2026-11-30',125.1234,
 'cash',a.id,'91000000-0000-4000-8000-000000000021'
FROM public.chart_of_accounts a
WHERE a.company_id='92000000-0000-4000-8000-000000000021' AND a.account_code='1110';

SELECT is((SELECT receipt_number FROM public.sales_receipts),'RCT-0001','receipt reference is generated automatically');
SELECT is((SELECT amount FROM public.sales_receipts),125.1234::numeric,'receipt amount preserves four decimal places');
SELECT is((SELECT status FROM public.sales_receipts),'draft','new receipt starts as a non-posting draft');
SELECT is((SELECT to_status FROM public.sales_receipt_status_history),'draft','initial receipt status is recorded');
SELECT is((SELECT count(*)::integer FROM public.sales_receipt_status_history),1,'one initial history record is created');
SELECT ok(has_table_privilege('authenticated','public.sales_receipts','SELECT'),'authenticated role has receipt read access');
SELECT ok(has_column_privilege('authenticated','public.sales_receipts','company_id','INSERT'),'authenticated role has receipt draft insert access');
SELECT ok(NOT has_table_privilege('authenticated','public.sales_receipt_status_history','INSERT'),'authenticated users cannot write receipt history directly');

SELECT throws_ok(
 $$ INSERT INTO public.sales_receipts(company_id,customer_party_id,amount,payment_method,payment_account_id,created_by)
    VALUES ('92000000-0000-4000-8000-000000000021','93000000-0000-4000-8000-000000000022',10,'cash',
      (SELECT id FROM public.chart_of_accounts WHERE company_id='92000000-0000-4000-8000-000000000021' AND account_code='1110'),
      '91000000-0000-4000-8000-000000000021') $$,
 '23514','Receipt customer must be an active customer in this company',
 'supplier-only parties cannot be used as receipt customers'
);

SELECT throws_ok(
 $$ INSERT INTO public.sales_receipts(company_id,customer_party_id,amount,payment_method,payment_account_id,created_by)
    VALUES ('92000000-0000-4000-8000-000000000021','93000000-0000-4000-8000-000000000021',10,'bank',
      (SELECT id FROM public.chart_of_accounts WHERE company_id='92000000-0000-4000-8000-000000000021' AND account_code='1110'),
      '91000000-0000-4000-8000-000000000021') $$,
 '23514','Receipt payment account must be an active postable account matching the selected payment method',
 'cash account cannot be selected for a bank receipt'
);

SELECT throws_ok(
 $$ INSERT INTO public.sales_receipts(company_id,customer_party_id,amount,payment_method,payment_account_id,currency_code,created_by)
    VALUES ('92000000-0000-4000-8000-000000000021','93000000-0000-4000-8000-000000000021',10,'cash',
      (SELECT id FROM public.chart_of_accounts WHERE company_id='92000000-0000-4000-8000-000000000021' AND account_code='1110'),
      'USD','91000000-0000-4000-8000-000000000021') $$,
 '22023','Receipt currency must match the company base currency until foreign-currency receipts are supported',
 'foreign-currency receipts are blocked until FX receipt accounting is supported'
);

SELECT throws_ok(
 $$ INSERT INTO public.sales_receipts(company_id,customer_party_id,amount,payment_method,payment_account_id,created_by)
    VALUES ('92000000-0000-4000-8000-000000000021','93000000-0000-4000-8000-000000000021',0,'cash',
      (SELECT id FROM public.chart_of_accounts WHERE company_id='92000000-0000-4000-8000-000000000021' AND account_code='1110'),
      '91000000-0000-4000-8000-000000000021') $$,
 '23514',NULL,'zero-value receipts are rejected'
);

SELECT throws_ok(
 $$ DELETE FROM public.sales_receipt_status_history $$,
 '42501','Customer receipt status history is immutable',
 'receipt history cannot be deleted'
);


SELECT throws_ok(
 $$ UPDATE public.sales_receipts SET status='posted' WHERE receipt_number='RCT-0001' $$,
 '42501','Receipt status can only change through the controlled receipt lifecycle',
 'receipt cannot be marked posted through a direct table update'
);

SELECT throws_ok(
 $$ DELETE FROM public.sales_receipts WHERE receipt_number='RCT-0001' $$,
 '23514','Customer receipt records cannot be deleted; use the controlled cancellation workflow',
 'receipt records cannot be deleted'
);

SELECT * FROM extensions.finish();
ROLLBACK;
