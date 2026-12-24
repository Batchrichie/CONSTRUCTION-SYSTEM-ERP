BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(10);

INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
VALUES
 ('91000000-0000-4000-8000-000000000961','authenticated','authenticated','phase96-accountant@example.test','',now(),'{}','{}'),
 ('91000000-0000-4000-8000-000000000962','authenticated','authenticated','phase96-viewer@example.test','',now(),'{}','{}');

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES ('92000000-0000-4000-8000-000000000961','Phase 9.6 Test Ltd','Phase 9.6 Test','GHS','GH','91000000-0000-4000-8000-000000000961');
SELECT private.seed_default_chart_of_accounts('92000000-0000-4000-8000-000000000961');

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '92000000-0000-4000-8000-000000000961',u.user_id,r.id,'active',now()
FROM (VALUES
 ('91000000-0000-4000-8000-000000000961'::uuid,'accountant'),
 ('91000000-0000-4000-8000-000000000962'::uuid,'viewer')
) u(user_id,role_code)
JOIN public.roles r ON r.code=u.role_code;

INSERT INTO public.business_parties(id,company_id,party_code,legal_name,is_supplier,status,created_by)
VALUES ('93000000-0000-4000-8000-000000000961','92000000-0000-4000-8000-000000000961','P96-S1','Phase 9.6 Supplier',true,'active','91000000-0000-4000-8000-000000000961');

INSERT INTO public.fiscal_years(id,company_id,year_code,start_date,end_date,status,created_by)
VALUES ('94000000-0000-4000-8000-000000000961','92000000-0000-4000-8000-000000000961','FY2026','2026-01-01','2026-12-31','open','91000000-0000-4000-8000-000000000961');
INSERT INTO public.accounting_periods(id,company_id,fiscal_year_id,period_number,period_name,start_date,end_date,status)
VALUES ('95000000-0000-4000-8000-000000000961','92000000-0000-4000-8000-000000000961','94000000-0000-4000-8000-000000000961',1,'FY2026','2026-01-01','2026-12-31','open');

INSERT INTO public.projects(id,company_id,project_code,name,created_by)
VALUES ('96000000-0000-4000-8000-000000000961','92000000-0000-4000-8000-000000000961','P96-PROJ-1','AP Reconciliation Test Project','91000000-0000-4000-8000-000000000961');

INSERT INTO public.supplier_bills(
 company_id,supplier_party_id,supplier_invoice_reference,bill_date,due_date,currency_code,tax_amount,created_by
)
VALUES (
 '92000000-0000-4000-8000-000000000961','93000000-0000-4000-8000-000000000961',
 'P96-BILL-001','2026-06-01','2026-06-30','GHS',0,'91000000-0000-4000-8000-000000000961'
);
INSERT INTO public.supplier_bill_items(company_id,bill_id,line_number,description,unit,quantity,unit_rate,account_id,project_id)
SELECT b.company_id,b.id,1,'Construction materials','item',2,100,a.id,'96000000-0000-4000-8000-000000000961'
FROM public.supplier_bills b
JOIN public.chart_of_accounts a ON a.company_id=b.company_id AND a.account_code='5100'
WHERE b.company_id='92000000-0000-4000-8000-000000000961';

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000961',true);
SELECT extensions.lives_ok(
 $$ SELECT public.approve_and_post_supplier_bill(
   '92000000-0000-4000-8000-000000000961',
   (SELECT id FROM public.supplier_bills WHERE supplier_invoice_reference='P96-BILL-001')
 ) $$,
 'accountant posts a supplier bill for GHS 200'
);

INSERT INTO public.supplier_payments(
 company_id,supplier_party_id,payment_date,currency_code,amount,payment_method,payment_account_id,external_reference
)
SELECT '92000000-0000-4000-8000-000000000961',
 '93000000-0000-4000-8000-000000000961','2026-12-15','GHS',75,'bank',a.id,'P96-PAY-001'
FROM public.chart_of_accounts a
WHERE a.company_id='92000000-0000-4000-8000-000000000961' AND a.account_code='1120';
SELECT extensions.lives_ok(
 $$ SELECT public.post_supplier_payment(
   '92000000-0000-4000-8000-000000000961',
   (SELECT id FROM public.supplier_payments WHERE external_reference='P96-PAY-001')
 ) $$,
 'accountant posts a supplier payment for GHS 75'
);

SELECT extensions.ok(
 has_function_privilege('authenticated','public.supplier_payables_gl_reconciliation(uuid,date)','EXECUTE'),
 'authenticated users can invoke the permission-checked AP reconciliation report'
);
SELECT extensions.is(
 (SELECT subledger_balance FROM public.supplier_payables_gl_reconciliation('92000000-0000-4000-8000-000000000961','2026-12-15')),
 125::numeric,
 'AP subledger is posted bills less posted payments, without double-counting allocations'
);
SELECT extensions.is(
 (SELECT gl_balance FROM public.supplier_payables_gl_reconciliation('92000000-0000-4000-8000-000000000961','2026-12-15')),
 125::numeric,
 'GL balance uses the credit-normal Trade Payables control account'
);
SELECT extensions.is(
 (SELECT difference FROM public.supplier_payables_gl_reconciliation('92000000-0000-4000-8000-000000000961','2026-12-15')),
 0::numeric,
 'matching AP subledger and GL balances produce zero variance'
);
SELECT extensions.ok(
 (SELECT is_reconciled FROM public.supplier_payables_gl_reconciliation('92000000-0000-4000-8000-000000000961','2026-12-15')),
 'matching AP balances are marked reconciled'
);
SELECT extensions.is(
 (SELECT subledger_balance FROM public.supplier_payables_gl_reconciliation('92000000-0000-4000-8000-000000000961','2026-12-14')),
 200::numeric,
 'historical cut-off excludes supplier payments posted after the reporting date'
);
SELECT extensions.is(
 (SELECT control_account_code FROM public.supplier_payables_gl_reconciliation('92000000-0000-4000-8000-000000000961','2026-12-15')),
 '2110'::text,
 'reconciliation identifies the Trade Payables control account'
);
SELECT extensions.throws_ok(
 $$ SELECT * FROM public.supplier_payables_gl_reconciliation('92000000-0000-4000-8000-000000000961',NULL) $$,
 '22023','Company and reporting date are required',
 'null reporting date is rejected'
);
RESET ROLE;

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000962',true);
SELECT extensions.throws_ok(
 $$ SELECT * FROM public.supplier_payables_gl_reconciliation('92000000-0000-4000-8000-000000000961','2026-12-15') $$,
 '42501','You do not have permission to view complete payables reconciliation for this company',
 'viewer without accounting read permission cannot access AP reconciliation'
);
RESET ROLE;

SELECT set_config('request.jwt.claim.sub','',true);
SELECT extensions.throws_ok(
 $$ SELECT * FROM public.supplier_payables_gl_reconciliation('92000000-0000-4000-8000-000000000961','2026-12-15') $$,
 '28000','Authentication is required',
 'anonymous execution is rejected'
);
SELECT * FROM extensions.finish();
ROLLBACK;
