BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(20);

INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
VALUES
 ('91000000-0000-4000-8000-000000000044','authenticated','authenticated','phase853-accountant@example.test','',now(),'{}','{}'),
 ('91000000-0000-4000-8000-000000000045','authenticated','authenticated','phase853-viewer@example.test','',now(),'{}','{}');

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES('92000000-0000-4000-8000-000000000044','Phase 8.5.3 Test Ltd','Phase 8.5.3 Test','GHS','GH','91000000-0000-4000-8000-000000000044');
SELECT private.seed_default_chart_of_accounts('92000000-0000-4000-8000-000000000044');

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '92000000-0000-4000-8000-000000000044',u.user_id,r.id,'active',now()
FROM (VALUES
 ('91000000-0000-4000-8000-000000000044'::uuid,'accountant'),
 ('91000000-0000-4000-8000-000000000045'::uuid,'viewer')
) u(user_id,role_code)
JOIN public.roles r ON r.code=u.role_code;

INSERT INTO public.business_parties(id,company_id,party_code,legal_name,is_customer,status,created_by)
VALUES
 ('93000000-0000-4000-8000-000000000044','92000000-0000-4000-8000-000000000044','T853-C1','Allocation Customer One',true,'active','91000000-0000-4000-8000-000000000044'),
 ('93000000-0000-4000-8000-000000000045','92000000-0000-4000-8000-000000000044','T853-C2','Allocation Customer Two',true,'active','91000000-0000-4000-8000-000000000044');

INSERT INTO public.fiscal_years(id,company_id,year_code,start_date,end_date,status,created_by)
VALUES('94000000-0000-4000-8000-000000000044','92000000-0000-4000-8000-000000000044','FY2026','2026-01-01','2026-12-31','open','91000000-0000-4000-8000-000000000044');
INSERT INTO public.accounting_periods(id,company_id,fiscal_year_id,period_number,period_name,start_date,end_date,status)
VALUES('95000000-0000-4000-8000-000000000044','92000000-0000-4000-8000-000000000044','94000000-0000-4000-8000-000000000044',1,'Full year','2026-01-01','2026-12-31','open');

INSERT INTO public.sales_invoices(id,company_id,customer_party_id,title,invoice_date,currency_code,tax_amount,created_by)
VALUES
 ('96000000-0000-4000-8000-000000000044','92000000-0000-4000-8000-000000000044','93000000-0000-4000-8000-000000000044','Invoice One','2026-06-01','GHS',0,'91000000-0000-4000-8000-000000000044'),
 ('96000000-0000-4000-8000-000000000045','92000000-0000-4000-8000-000000000044','93000000-0000-4000-8000-000000000044','Invoice Two','2026-06-01','GHS',0,'91000000-0000-4000-8000-000000000044'),
 ('96000000-0000-4000-8000-000000000046','92000000-0000-4000-8000-000000000044','93000000-0000-4000-8000-000000000044','Invoice Three','2026-06-01','GHS',0,'91000000-0000-4000-8000-000000000044'),
 ('96000000-0000-4000-8000-000000000047','92000000-0000-4000-8000-000000000044','93000000-0000-4000-8000-000000000045','Other Customer Invoice','2026-06-01','GHS',0,'91000000-0000-4000-8000-000000000044');

INSERT INTO public.sales_invoice_items(company_id,invoice_id,line_number,description,unit,quantity,unit_rate)
VALUES
 ('92000000-0000-4000-8000-000000000044','96000000-0000-4000-8000-000000000044',1,'Work','item',1,100),
 ('92000000-0000-4000-8000-000000000044','96000000-0000-4000-8000-000000000045',1,'Work','item',1,200),
 ('92000000-0000-4000-8000-000000000044','96000000-0000-4000-8000-000000000046',1,'Work','item',1,100),
 ('92000000-0000-4000-8000-000000000044','96000000-0000-4000-8000-000000000047',1,'Work','item',1,20);

INSERT INTO public.sales_receipts(id,company_id,customer_party_id,receipt_date,amount,payment_method,payment_account_id,created_by)
SELECT x.id,'92000000-0000-4000-8000-000000000044','93000000-0000-4000-8000-000000000044','2026-06-15',x.amount,'cash',a.id,'91000000-0000-4000-8000-000000000044'
FROM (VALUES
 ('97000000-0000-4000-8000-000000000044'::uuid,150::numeric),
 ('97000000-0000-4000-8000-000000000045'::uuid,100::numeric),
 ('97000000-0000-4000-8000-000000000046'::uuid,150::numeric),
 ('97000000-0000-4000-8000-000000000047'::uuid,20::numeric),
 ('97000000-0000-4000-8000-000000000048'::uuid,100::numeric)
) x(id,amount)
JOIN public.chart_of_accounts a
 ON a.company_id='92000000-0000-4000-8000-000000000044' AND a.account_code='1110';

SELECT extensions.ok(
 has_function_privilege('authenticated','public.allocate_sales_receipt(uuid,uuid,uuid,numeric,text)','EXECUTE'),
 'authenticated role can call the controlled receipt allocation RPC'
);

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000044',true);

SELECT public.issue_sales_invoice('92000000-0000-4000-8000-000000000044','96000000-0000-4000-8000-000000000044');
SELECT public.issue_sales_invoice('92000000-0000-4000-8000-000000000044','96000000-0000-4000-8000-000000000045');
SELECT public.issue_sales_invoice('92000000-0000-4000-8000-000000000044','96000000-0000-4000-8000-000000000046');
SELECT public.issue_sales_invoice('92000000-0000-4000-8000-000000000044','96000000-0000-4000-8000-000000000047');
SELECT public.post_sales_receipt('92000000-0000-4000-8000-000000000044','97000000-0000-4000-8000-000000000044');
SELECT public.post_sales_receipt('92000000-0000-4000-8000-000000000044','97000000-0000-4000-8000-000000000045');
SELECT public.post_sales_receipt('92000000-0000-4000-8000-000000000044','97000000-0000-4000-8000-000000000046');
SELECT public.post_sales_receipt('92000000-0000-4000-8000-000000000044','97000000-0000-4000-8000-000000000048');

SELECT extensions.is(
 public.allocate_sales_receipt('92000000-0000-4000-8000-000000000044','97000000-0000-4000-8000-000000000044','96000000-0000-4000-8000-000000000044',60,'phase853-alloc-001'),
 public.allocate_sales_receipt('92000000-0000-4000-8000-000000000044','97000000-0000-4000-8000-000000000044','96000000-0000-4000-8000-000000000044',60,'phase853-alloc-001'),
 'repeating an identical allocation request returns the original allocation id'
);
SELECT extensions.lives_ok(
 $alloc$ SELECT public.allocate_sales_receipt('92000000-0000-4000-8000-000000000044','97000000-0000-4000-8000-000000000044','96000000-0000-4000-8000-000000000044',40,'phase853-alloc-002') $alloc$,
 'a partial receipt can complete the invoice using a second allocation'
);
SELECT extensions.lives_ok(
 $alloc$ SELECT public.allocate_sales_receipt('92000000-0000-4000-8000-000000000044','97000000-0000-4000-8000-000000000044','96000000-0000-4000-8000-000000000045',50,'phase853-alloc-003') $alloc$,
 'one receipt can be split across multiple invoices'
);
SELECT extensions.lives_ok(
 $alloc$ SELECT public.allocate_sales_receipt('92000000-0000-4000-8000-000000000044','97000000-0000-4000-8000-000000000045','96000000-0000-4000-8000-000000000045',100,'phase853-alloc-004') $alloc$,
 'multiple receipts can be applied to the same invoice'
);
SELECT extensions.lives_ok(
 $alloc$ SELECT public.allocate_sales_receipt('92000000-0000-4000-8000-000000000044','97000000-0000-4000-8000-000000000046','96000000-0000-4000-8000-000000000046',100,'phase853-alloc-005') $alloc$,
 'an overpayment can be partially allocated while leaving an unapplied balance'
);
SELECT extensions.is(
 (SELECT unallocated_amount FROM public.sales_receipt_balances WHERE receipt_id='97000000-0000-4000-8000-000000000046'),
 50::numeric,'receipt overpayment remains available as an unapplied customer balance'
);
SELECT extensions.is(
 (SELECT outstanding_amount FROM public.sales_invoice_balances WHERE invoice_id='96000000-0000-4000-8000-000000000044'),
 0::numeric,'fully allocated invoice has zero outstanding balance'
);
SELECT extensions.is(
 (SELECT outstanding_amount FROM public.sales_invoice_balances WHERE invoice_id='96000000-0000-4000-8000-000000000045'),
 50::numeric,'partial and multiple receipt allocations reduce invoice outstanding balance correctly'
);
SELECT extensions.throws_ok(
 $alloc$ SELECT public.allocate_sales_receipt('92000000-0000-4000-8000-000000000044','97000000-0000-4000-8000-000000000044','96000000-0000-4000-8000-000000000044',1,'phase853-alloc-over-1') $alloc$,
 '23514','Allocation exceeds the receipt unallocated balance',
 'allocation cannot exceed the receipt amount'
);
SELECT extensions.throws_ok(
 $alloc$ SELECT public.allocate_sales_receipt('92000000-0000-4000-8000-000000000044','97000000-0000-4000-8000-000000000048','96000000-0000-4000-8000-000000000045',51,'phase853-alloc-over-2') $alloc$,
 '23514','Allocation exceeds the invoice outstanding balance',
 'allocation cannot exceed invoice outstanding amount'
);
SELECT extensions.throws_ok(
 $alloc$ SELECT public.allocate_sales_receipt('92000000-0000-4000-8000-000000000044','97000000-0000-4000-8000-000000000044','96000000-0000-4000-8000-000000000047',10,'phase853-alloc-wrong-customer') $alloc$,
 '23514','Receipt and invoice must belong to the same customer',
 'receipt cannot be allocated to another customer invoice'
);
SELECT extensions.throws_ok(
 $alloc$ SELECT public.allocate_sales_receipt('92000000-0000-4000-8000-000000000044','97000000-0000-4000-8000-000000000044','96000000-0000-4000-8000-000000000045',50,'phase853-alloc-001') $alloc$,
 '23505','Allocation request key was already used with a different payload',
 'idempotency key cannot be reused with a different allocation payload'
);
SELECT extensions.throws_ok(
 $alloc$ SELECT public.allocate_sales_receipt('92000000-0000-4000-8000-000000000044','97000000-0000-4000-8000-000000000047','96000000-0000-4000-8000-000000000046',1,'phase853-draft-receipt') $alloc$,
 '22023','Only posted customer receipts can be allocated',
 'draft receipts cannot be allocated'
);

SELECT extensions.throws_ok(
 $alloc$ SELECT public.cancel_sales_invoice('92000000-0000-4000-8000-000000000044','96000000-0000-4000-8000-000000000044',date '2026-06-20','Cancellation test') $alloc$,
 '23514','An invoice with allocated customer receipts cannot be cancelled until its allocations are resolved',
 'invoice cancellation is blocked while receipts remain allocated'
);

RESET ROLE;
SELECT extensions.throws_ok(
 $alloc$ UPDATE public.sales_receipt_allocations SET amount=amount+1 WHERE idempotency_key='phase853-alloc-001' $alloc$,
 '42501','Customer receipt allocations are immutable',
 'allocation records cannot be edited after posting'
);
SELECT extensions.throws_ok(
 $alloc$ DELETE FROM public.sales_receipt_allocations WHERE idempotency_key='phase853-alloc-001' $alloc$,
 '42501','Customer receipt allocations are immutable',
 'allocation records cannot be deleted'
);
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000045',true);
SELECT extensions.throws_ok(
 $alloc$ SELECT public.allocate_sales_receipt('92000000-0000-4000-8000-000000000044','97000000-0000-4000-8000-000000000044','96000000-0000-4000-8000-000000000046',1,'phase853-viewer-allocate') $alloc$,
 '42501','You do not have permission to allocate customer receipts for this company',
 'viewer cannot allocate customer receipts'
);
RESET ROLE;

SELECT extensions.is(
 (SELECT count(*)::integer FROM public.sales_receipt_allocations WHERE company_id='92000000-0000-4000-8000-000000000044'),
 5,'only the five valid allocation records were created'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.journal_entries
  WHERE company_id='92000000-0000-4000-8000-000000000044'
    AND source_module='sales_receipts' AND source_type='customer_receipt'),
 3,'allocations do not create duplicate receipt journal entries'
);

SELECT * FROM extensions.finish();
ROLLBACK;
