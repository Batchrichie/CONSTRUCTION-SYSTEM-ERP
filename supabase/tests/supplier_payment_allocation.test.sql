BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(28);

INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
VALUES
 ('91000000-0000-4000-8000-000000000941','authenticated','authenticated','phase94-accountant@example.test','',now(),'{}','{}'),
 ('91000000-0000-4000-8000-000000000942','authenticated','authenticated','phase94-viewer@example.test','',now(),'{}','{}');
INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES ('92000000-0000-4000-8000-000000000941','Phase 9.4 Test Ltd','Phase 9.4 Test','GHS','GH','91000000-0000-4000-8000-000000000941');
SELECT private.seed_default_chart_of_accounts('92000000-0000-4000-8000-000000000941');

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '92000000-0000-4000-8000-000000000941',u.user_id,r.id,'active',now()
FROM (VALUES
 ('91000000-0000-4000-8000-000000000941'::uuid,'accountant'),
 ('91000000-0000-4000-8000-000000000942'::uuid,'viewer')
) u(user_id,role_code) JOIN public.roles r ON r.code=u.role_code;

INSERT INTO public.business_parties(id,company_id,party_code,legal_name,is_supplier,status,created_by)
VALUES
 ('93000000-0000-4000-8000-000000000941','92000000-0000-4000-8000-000000000941','P94-S1','Phase 9.4 Supplier A',true,'active','91000000-0000-4000-8000-000000000941'),
 ('93000000-0000-4000-8000-000000000942','92000000-0000-4000-8000-000000000941','P94-S2','Phase 9.4 Supplier B',true,'active','91000000-0000-4000-8000-000000000941');

INSERT INTO public.fiscal_years(id,company_id,year_code,start_date,end_date,status,created_by)
VALUES ('94000000-0000-4000-8000-000000000941','92000000-0000-4000-8000-000000000941','FY2026','2026-01-01','2026-12-31','open','91000000-0000-4000-8000-000000000941');
INSERT INTO public.accounting_periods(id,company_id,fiscal_year_id,period_number,period_name,start_date,end_date,status)
VALUES ('95000000-0000-4000-8000-000000000941','92000000-0000-4000-8000-000000000941','94000000-0000-4000-8000-000000000941',1,'January','2026-01-01','2026-01-31','open');

DO $$
DECLARE
  v_asset uuid;
BEGIN
  SELECT id INTO v_asset FROM public.chart_of_accounts
  WHERE company_id='92000000-0000-4000-8000-000000000941'
    AND account_type='asset' AND is_active AND is_postable AND NOT is_control_account
    AND coalesce(account_subtype,'') NOT IN ('cash','bank','mobile_money')
  ORDER BY account_code LIMIT 1;
  IF v_asset IS NULL THEN RAISE EXCEPTION 'Test requires a non-control postable asset account'; END IF;

  INSERT INTO public.supplier_bills(id,company_id,supplier_party_id,bill_date,currency_code,created_by)
  VALUES
   ('96000000-0000-4000-8000-000000000941','92000000-0000-4000-8000-000000000941','93000000-0000-4000-8000-000000000941','2026-01-10','GHS','91000000-0000-4000-8000-000000000941'),
   ('96000000-0000-4000-8000-000000000942','92000000-0000-4000-8000-000000000941','93000000-0000-4000-8000-000000000941','2026-01-11','GHS','91000000-0000-4000-8000-000000000941'),
   ('96000000-0000-4000-8000-000000000943','92000000-0000-4000-8000-000000000941','93000000-0000-4000-8000-000000000942','2026-01-12','GHS','91000000-0000-4000-8000-000000000941');
  INSERT INTO public.supplier_bill_items(company_id,bill_id,line_number,description,unit,quantity,unit_rate,account_id)
  VALUES
   ('92000000-0000-4000-8000-000000000941','96000000-0000-4000-8000-000000000941',1,'Materials A','item',1,100,v_asset),
   ('92000000-0000-4000-8000-000000000941','96000000-0000-4000-8000-000000000941',2,'Materials B','item',1,0,v_asset),
   ('92000000-0000-4000-8000-000000000941','96000000-0000-4000-8000-000000000941',3,'Materials C','item',1,0,v_asset),
   ('92000000-0000-4000-8000-000000000941','96000000-0000-4000-8000-000000000942',1,'Materials D','item',1,50,v_asset),
   ('92000000-0000-4000-8000-000000000941','96000000-0000-4000-8000-000000000943',1,'Materials E','item',1,20,v_asset);
END $$;

INSERT INTO public.supplier_payments(id,company_id,supplier_party_id,payment_date,currency_code,amount,payment_method,payment_account_id,created_by)
SELECT x.id,'92000000-0000-4000-8000-000000000941',x.supplier_id,'2026-01-15','GHS',x.amount,'cash',a.id,'91000000-0000-4000-8000-000000000941'
FROM (VALUES
 ('97000000-0000-4000-8000-000000000941'::uuid,'93000000-0000-4000-8000-000000000941'::uuid,125.1234::numeric),
 ('97000000-0000-4000-8000-000000000942'::uuid,'93000000-0000-4000-8000-000000000941'::uuid,40::numeric),
 ('97000000-0000-4000-8000-000000000943'::uuid,'93000000-0000-4000-8000-000000000941'::uuid,10::numeric),
 ('97000000-0000-4000-8000-000000000944'::uuid,'93000000-0000-4000-8000-000000000941'::uuid,5::numeric)
) x(id,supplier_id,amount)
JOIN public.chart_of_accounts a ON a.company_id='92000000-0000-4000-8000-000000000941' AND a.account_code='1110';

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000941',true);
SELECT public.approve_and_post_supplier_bill('92000000-0000-4000-8000-000000000941','96000000-0000-4000-8000-000000000941');
SELECT public.approve_and_post_supplier_bill('92000000-0000-4000-8000-000000000941','96000000-0000-4000-8000-000000000942');
SELECT public.approve_and_post_supplier_bill('92000000-0000-4000-8000-000000000941','96000000-0000-4000-8000-000000000943');
SELECT public.post_supplier_payment('92000000-0000-4000-8000-000000000941','97000000-0000-4000-8000-000000000941');
SELECT public.post_supplier_payment('92000000-0000-4000-8000-000000000941','97000000-0000-4000-8000-000000000942');
SELECT public.post_supplier_payment('92000000-0000-4000-8000-000000000941','97000000-0000-4000-8000-000000000943');
RESET ROLE;

SELECT extensions.ok(to_regclass('public.supplier_payment_allocations') IS NOT NULL,'supplier payment allocation table exists');
SELECT extensions.ok((SELECT relrowsecurity FROM pg_class WHERE oid='public.supplier_payment_allocations'::regclass),'allocation table has RLS enabled');
SELECT extensions.ok(has_function_privilege('authenticated','public.allocate_supplier_payment(uuid,uuid,uuid,numeric,text)','EXECUTE'),'authenticated users can call the controlled allocation RPC');
SELECT extensions.ok(EXISTS(SELECT 1 FROM public.role_permissions rp JOIN public.roles r ON r.id=rp.role_id JOIN public.permissions p ON p.id=rp.permission_id WHERE r.code='accountant' AND p.code='supplier_payments.allocate'),'accountant role receives allocation permission');
SELECT extensions.ok((SELECT reloptions @> ARRAY['security_invoker=true'] FROM pg_class WHERE oid='public.supplier_bill_balances'::regclass),'supplier bill balance view uses security invoker');
SELECT extensions.ok((SELECT reloptions @> ARRAY['security_invoker=true'] FROM pg_class WHERE oid='public.supplier_payment_balances'::regclass),'supplier payment balance view uses security invoker');

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000942',true);
SELECT extensions.throws_ok(
 $$ SELECT public.allocate_supplier_payment('92000000-0000-4000-8000-000000000941','97000000-0000-4000-8000-000000000941','96000000-0000-4000-8000-000000000941',1,'phase94-viewer-denied') $$,
 '42501',NULL,'viewer cannot allocate supplier payments'
);
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000941',true);

SELECT extensions.lives_ok(
 $$ SELECT public.allocate_supplier_payment('92000000-0000-4000-8000-000000000941','97000000-0000-4000-8000-000000000941','96000000-0000-4000-8000-000000000941',60,'phase94-alloc-a-1') $$,
 'accountant can partially allocate a posted payment to a posted bill'
);
SELECT extensions.is(
 public.allocate_supplier_payment('92000000-0000-4000-8000-000000000941','97000000-0000-4000-8000-000000000941','96000000-0000-4000-8000-000000000941',60,'phase94-alloc-a-1'),
 (SELECT id FROM public.supplier_payment_allocations WHERE idempotency_key='phase94-alloc-a-1'),
 'retry with the same key and payload returns the original allocation'
);
SELECT extensions.throws_ok(
 $$ SELECT public.allocate_supplier_payment('92000000-0000-4000-8000-000000000941','97000000-0000-4000-8000-000000000941','96000000-0000-4000-8000-000000000941',61,'phase94-alloc-a-1') $$,
 '23505',NULL,'reusing an allocation key with a changed payload is rejected'
);
SELECT extensions.lives_ok(
 $$ SELECT public.allocate_supplier_payment('92000000-0000-4000-8000-000000000941','97000000-0000-4000-8000-000000000941','96000000-0000-4000-8000-000000000941',20,'phase94-alloc-a-2') $$,
 'one payment can have multiple partial allocations to the same bill'
);
SELECT extensions.lives_ok(
 $$ SELECT public.allocate_supplier_payment('92000000-0000-4000-8000-000000000941','97000000-0000-4000-8000-000000000941','96000000-0000-4000-8000-000000000942',30,'phase94-alloc-a-3') $$,
 'one payment can be allocated across multiple bills'
);
SELECT extensions.lives_ok(
 $$ SELECT public.allocate_supplier_payment('92000000-0000-4000-8000-000000000941','97000000-0000-4000-8000-000000000941','96000000-0000-4000-8000-000000000942',15.1234,'phase94-alloc-a-4') $$,
 'four-decimal allocations are supported'
);
SELECT extensions.is((SELECT outstanding_amount FROM public.supplier_bill_balances WHERE bill_id='96000000-0000-4000-8000-000000000941'),20::numeric,'partially settled bill has the correct outstanding balance');
SELECT extensions.is((SELECT outstanding_amount FROM public.supplier_bill_balances WHERE bill_id='96000000-0000-4000-8000-000000000942'),4.8766::numeric,'partially settled second bill has the correct outstanding balance');
SELECT extensions.is((SELECT unallocated_amount FROM public.supplier_payment_balances WHERE payment_id='97000000-0000-4000-8000-000000000941'),0::numeric,'fully allocated payment has zero unallocated balance');

SELECT extensions.lives_ok(
 $$ SELECT public.allocate_supplier_payment('92000000-0000-4000-8000-000000000941','97000000-0000-4000-8000-000000000942','96000000-0000-4000-8000-000000000941',20,'phase94-alloc-b-1') $$,
 'a second posted payment can settle the remaining bill balance'
);
SELECT extensions.is((SELECT settlement_status FROM public.supplier_bill_balances WHERE bill_id='96000000-0000-4000-8000-000000000941'),'paid','bill settlement status changes to paid');
SELECT extensions.is((SELECT unallocated_amount FROM public.supplier_payment_balances WHERE payment_id='97000000-0000-4000-8000-000000000942'),20::numeric,'unused portion of a payment remains as unapplied supplier credit');

SELECT extensions.throws_ok(
 $$ SELECT public.allocate_supplier_payment('92000000-0000-4000-8000-000000000941','97000000-0000-4000-8000-000000000943','96000000-0000-4000-8000-000000000942',5,'phase94-overbill') $$,
 '23514','Allocation exceeds the supplier bill outstanding balance','allocation cannot exceed the remaining bill balance'
);
SELECT extensions.throws_ok(
 $$ SELECT public.allocate_supplier_payment('92000000-0000-4000-8000-000000000941','97000000-0000-4000-8000-000000000943','96000000-0000-4000-8000-000000000942',11,'phase94-overpayment') $$,
 '23514','Allocation exceeds the supplier payment unallocated balance','allocation cannot exceed the remaining payment balance'
);
SELECT extensions.throws_ok(
 $$ SELECT public.allocate_supplier_payment('92000000-0000-4000-8000-000000000941','97000000-0000-4000-8000-000000000941','96000000-0000-4000-8000-000000000943',1,'phase94-cross-supplier') $$,
 '23514','Supplier payment and bill must belong to the same supplier','payment cannot be allocated to another supplier bill'
);
SELECT extensions.throws_ok(
 $$ SELECT public.allocate_supplier_payment('92000000-0000-4000-8000-000000000941','97000000-0000-4000-8000-000000000944','96000000-0000-4000-8000-000000000941',1,'phase94-draft-payment') $$,
 '22023','Only posted supplier payments can be allocated','draft supplier payments cannot be allocated'
);
SELECT extensions.throws_ok(
 $$ SELECT public.allocate_supplier_payment('92000000-0000-4000-8000-000000000941','97000000-0000-4000-8000-000000000941','96000000-0000-4000-8000-000000000941',1.00001,'phase94-precision') $$,
 '22023',NULL,'allocation rejects more than four decimal places'
);
SELECT extensions.throws_ok(
 $$ UPDATE public.supplier_payment_allocations SET amount=amount+1 WHERE idempotency_key='phase94-alloc-a-1' $$,
 '42501','Supplier payment allocations are immutable','allocation history cannot be edited');
RESET ROLE;

SELECT extensions.is((SELECT count(*)::integer FROM public.supplier_payment_allocations WHERE company_id='92000000-0000-4000-8000-000000000941'),5,'five valid allocation records are preserved');
SELECT extensions.is((SELECT count(*)::integer FROM public.audit_logs WHERE company_id='92000000-0000-4000-8000-000000000941' AND action='supplier_payment.allocated'),5,'each successful allocation creates one audit event');
SELECT extensions.is((SELECT count(*)::integer FROM public.journal_entries WHERE company_id='92000000-0000-4000-8000-000000000941' AND source_module='supplier_payments'),3,'allocation creates no duplicate general-ledger journal entries');

SELECT * FROM extensions.finish();
ROLLBACK;
