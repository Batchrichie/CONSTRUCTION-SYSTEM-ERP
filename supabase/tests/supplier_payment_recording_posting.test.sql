BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(28);

INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
VALUES
 ('91000000-0000-4000-8000-000000000931','authenticated','authenticated','phase93-accountant@example.test','',now(),'{}','{}'),
 ('91000000-0000-4000-8000-000000000932','authenticated','authenticated','phase93-viewer@example.test','',now(),'{}','{}');

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES ('92000000-0000-4000-8000-000000000931','Phase 9.3 Test Ltd','Phase 9.3 Test','GHS','GH','91000000-0000-4000-8000-000000000931');
SELECT private.seed_default_chart_of_accounts('92000000-0000-4000-8000-000000000931');

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '92000000-0000-4000-8000-000000000931',u.user_id,r.id,'active',now()
FROM (VALUES
 ('91000000-0000-4000-8000-000000000931'::uuid,'accountant'),
 ('91000000-0000-4000-8000-000000000932'::uuid,'viewer')
) u(user_id,role_code)
JOIN public.roles r ON r.code=u.role_code;

INSERT INTO public.business_parties(id,company_id,party_code,legal_name,is_supplier,is_customer,status,created_by)
VALUES
 ('93000000-0000-4000-8000-000000000931','92000000-0000-4000-8000-000000000931','P93-S1','Phase 9.3 Supplier',true,false,'active','91000000-0000-4000-8000-000000000931'),
 ('93000000-0000-4000-8000-000000000932','92000000-0000-4000-8000-000000000931','P93-C1','Customer Only Party',false,true,'active','91000000-0000-4000-8000-000000000931');

INSERT INTO public.fiscal_years(id,company_id,year_code,start_date,end_date,status,created_by)
VALUES ('94000000-0000-4000-8000-000000000931','92000000-0000-4000-8000-000000000931','FY2026','2026-01-01','2026-12-31','open','91000000-0000-4000-8000-000000000931');
INSERT INTO public.accounting_periods(id,company_id,fiscal_year_id,period_number,period_name,start_date,end_date,status)
VALUES ('95000000-0000-4000-8000-000000000931','92000000-0000-4000-8000-000000000931','94000000-0000-4000-8000-000000000931',1,'January','2026-01-01','2026-01-31','open');

CREATE TEMP TABLE _phase93_payments(kind text PRIMARY KEY,payment_id uuid NOT NULL);
INSERT INTO public.supplier_payments(
 id,company_id,supplier_party_id,payment_date,currency_code,amount,
 payment_method,payment_account_id,external_reference,created_by
)
SELECT '96000000-0000-4000-8000-000000000931',
 '92000000-0000-4000-8000-000000000931',
 '93000000-0000-4000-8000-000000000931',
 date '2026-01-15','GHS',125.1234,'cash',a.id,'CASH-PAY-001',
 '91000000-0000-4000-8000-000000000931'
FROM public.chart_of_accounts a
WHERE a.company_id='92000000-0000-4000-8000-000000000931' AND a.account_code='1110';
INSERT INTO public.supplier_payments(
 id,company_id,supplier_party_id,payment_date,currency_code,amount,
 payment_method,payment_account_id,external_reference,created_by
)
SELECT '96000000-0000-4000-8000-000000000932',
 '92000000-0000-4000-8000-000000000931',
 '93000000-0000-4000-8000-000000000931',
 date '2027-01-15','GHS',50,'bank',a.id,'CLOSED-PERIOD',
 '91000000-0000-4000-8000-000000000931'
FROM public.chart_of_accounts a
WHERE a.company_id='92000000-0000-4000-8000-000000000931'
  AND a.account_type='asset' AND a.account_subtype='bank' AND a.is_active AND a.is_postable
ORDER BY a.account_code LIMIT 1;
INSERT INTO _phase93_payments VALUES
 ('valid','96000000-0000-4000-8000-000000000931'),
 ('closed','96000000-0000-4000-8000-000000000932');
GRANT SELECT ON _phase93_payments TO authenticated;

SELECT extensions.ok(to_regclass('public.supplier_payments') IS NOT NULL,'supplier payment header table exists');
SELECT extensions.ok(to_regclass('public.supplier_payment_status_history') IS NOT NULL,'supplier payment status history table exists');
SELECT extensions.ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.supplier_payments'::regclass),'supplier payment table has RLS enabled');
SELECT extensions.ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.supplier_payment_status_history'::regclass),'supplier payment history has RLS enabled');
SELECT extensions.ok(has_function_privilege('authenticated','public.post_supplier_payment(uuid,uuid)','EXECUTE'),'authenticated users can call the controlled posting RPC');
SELECT extensions.ok(EXISTS(
 SELECT 1 FROM public.role_permissions rp JOIN public.roles r ON r.id=rp.role_id
 JOIN public.permissions p ON p.id=rp.permission_id
 WHERE r.code='accountant' AND p.code='supplier_payments.post'
),'accountant role receives supplier payment posting permission');
SELECT extensions.is((SELECT payment_number FROM public.supplier_payments WHERE id='96000000-0000-4000-8000-000000000931'),'SPY-0001','supplier payment number is generated per company');
SELECT extensions.is((SELECT status FROM public.supplier_payments WHERE id='96000000-0000-4000-8000-000000000931'),'draft','new supplier payments remain drafts');
SELECT extensions.is((SELECT count(*)::integer FROM public.supplier_payment_status_history WHERE payment_id='96000000-0000-4000-8000-000000000931'),1,'payment creation records initial status history');

SELECT extensions.throws_ok(
 $$ INSERT INTO public.supplier_payments(company_id,supplier_party_id,payment_date,amount,payment_method,payment_account_id,created_by)
    SELECT '92000000-0000-4000-8000-000000000931','93000000-0000-4000-8000-000000000931',date '2026-01-15',1.00001,'cash',a.id,'91000000-0000-4000-8000-000000000931'
    FROM public.chart_of_accounts a WHERE a.company_id='92000000-0000-4000-8000-000000000931' AND a.account_code='1110' $$,
 '23514',NULL,'supplier payment rejects amounts with more than four decimal places'
);
SELECT extensions.throws_ok(
 $$ INSERT INTO public.supplier_payments(company_id,supplier_party_id,payment_date,amount,payment_method,payment_account_id,created_by)
    SELECT '92000000-0000-4000-8000-000000000931','93000000-0000-4000-8000-000000000932',date '2026-01-15',1,'cash',a.id,'91000000-0000-4000-8000-000000000931'
    FROM public.chart_of_accounts a WHERE a.company_id='92000000-0000-4000-8000-000000000931' AND a.account_code='1110' $$,
 '23514','Payment supplier must be an active supplier in this company','customer-only parties cannot be paid as suppliers'
);
SELECT extensions.throws_ok(
 $$ INSERT INTO public.supplier_payments(company_id,supplier_party_id,payment_date,amount,payment_method,payment_account_id,created_by)
    SELECT '92000000-0000-4000-8000-000000000931','93000000-0000-4000-8000-000000000931',date '2026-01-15',1,'mobile_money',a.id,'91000000-0000-4000-8000-000000000931'
    FROM public.chart_of_accounts a WHERE a.company_id='92000000-0000-4000-8000-000000000931' AND a.account_code='1110' $$,
 '23514','Payment account must be an active postable Cash, Bank or Mobile Money account matching the payment method','payment method must match the selected cash/bank/mobile money account'
);
SELECT extensions.throws_ok(
 $$ INSERT INTO public.supplier_payments(company_id,supplier_party_id,payment_date,currency_code,amount,payment_method,payment_account_id,created_by)
    SELECT '92000000-0000-4000-8000-000000000931','93000000-0000-4000-8000-000000000931',date '2026-01-15','USD',1,'cash',a.id,'91000000-0000-4000-8000-000000000931'
    FROM public.chart_of_accounts a WHERE a.company_id='92000000-0000-4000-8000-000000000931' AND a.account_code='1110' $$,
 '22023','Supplier payment currency must match the company base currency until foreign-currency payments are supported','foreign-currency supplier payments are rejected without an approved rate workflow'
);

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000932',true);
SELECT extensions.throws_ok(
 $$ SELECT public.post_supplier_payment('92000000-0000-4000-8000-000000000931','96000000-0000-4000-8000-000000000931') $$,
 '42501','You do not have permission to post supplier payments for this company','viewer cannot post supplier payments'
);
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000931',true);
SELECT extensions.throws_ok(
 $$ SELECT public.post_supplier_payment('92000000-0000-4000-8000-000000000931','96000000-0000-4000-8000-000000000932') $$,
 'P0001','No open accounting period covers the supplier payment date','payment posting is rejected outside an open accounting period'
);
SELECT extensions.lives_ok(
 $$ SELECT public.post_supplier_payment('92000000-0000-4000-8000-000000000931','96000000-0000-4000-8000-000000000931') $$,
 'authorised accountant can post a valid supplier payment'
);
RESET ROLE;

SELECT extensions.is((SELECT status FROM public.supplier_payments WHERE id='96000000-0000-4000-8000-000000000931'),'posted','supplier payment changes to posted');
SELECT extensions.ok((SELECT posted_journal_entry_id IS NOT NULL FROM public.supplier_payments WHERE id='96000000-0000-4000-8000-000000000931'),'posted payment stores its journal link');
SELECT extensions.is((SELECT status FROM public.journal_entries WHERE id=(SELECT posted_journal_entry_id FROM public.supplier_payments WHERE id='96000000-0000-4000-8000-000000000931')),'posted','supplier payment creates a posted journal');
SELECT extensions.is((SELECT l.debit FROM public.journal_lines l JOIN public.chart_of_accounts a ON a.company_id=l.company_id AND a.id=l.account_id WHERE l.journal_entry_id=(SELECT posted_journal_entry_id FROM public.supplier_payments WHERE id='96000000-0000-4000-8000-000000000931') AND a.account_code='2110'),125.1234::numeric,'posting debits Trade Payables by the payment amount');
SELECT extensions.is((SELECT l.credit FROM public.journal_lines l JOIN public.chart_of_accounts a ON a.company_id=l.company_id AND a.id=l.account_id WHERE l.journal_entry_id=(SELECT posted_journal_entry_id FROM public.supplier_payments WHERE id='96000000-0000-4000-8000-000000000931') AND a.account_code='1110'),125.1234::numeric,'posting credits the selected Cash account');
SELECT extensions.is((SELECT count(*)::integer FROM public.journal_lines WHERE journal_entry_id=(SELECT posted_journal_entry_id FROM public.supplier_payments WHERE id='96000000-0000-4000-8000-000000000931')),2,'supplier payment creates exactly two balanced journal lines');
SELECT extensions.is((SELECT count(*)::integer FROM public.supplier_payment_status_history WHERE payment_id='96000000-0000-4000-8000-000000000931'),2,'payment history records draft and posted transitions');
SELECT extensions.is((SELECT count(*)::integer FROM public.audit_logs WHERE company_id='92000000-0000-4000-8000-000000000931' AND entity_table='supplier_payments' AND entity_id='96000000-0000-4000-8000-000000000931' AND action='supplier_payment.posted'),1,'successful payment posting creates one audit event');
SELECT extensions.is(
 public.post_supplier_payment('92000000-0000-4000-8000-000000000931','96000000-0000-4000-8000-000000000931'),
 (SELECT journal_number FROM public.journal_entries WHERE id=(SELECT posted_journal_entry_id FROM public.supplier_payments WHERE id='96000000-0000-4000-8000-000000000931')),
 'repeated payment posting returns the original journal number'
);
SELECT extensions.is((SELECT count(*)::integer FROM public.journal_entries WHERE company_id='92000000-0000-4000-8000-000000000931' AND source_module='supplier_payments' AND source_type='supplier_payment' AND source_id='96000000-0000-4000-8000-000000000931'),1,'idempotent retry does not create a duplicate payment journal');
SELECT extensions.throws_ok(
 $$ UPDATE public.supplier_payments SET status='draft' WHERE id='96000000-0000-4000-8000-000000000931' $$,
 '42501','Supplier payment status can only change through the controlled posting workflow','posted payment status cannot be changed directly'
);
SELECT extensions.throws_ok(
 $$ UPDATE public.supplier_payment_status_history SET note='tampered' WHERE payment_id='96000000-0000-4000-8000-000000000931' $$,
 '42501','Supplier payment status history is immutable','supplier payment history cannot be edited');

SELECT * FROM extensions.finish();
ROLLBACK;
