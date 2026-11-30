BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(20);

INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
VALUES
 ('91000000-0000-4000-8000-000000000028','authenticated','authenticated','phase852-accountant@example.test','',now(),'{}','{}'),
 ('91000000-0000-4000-8000-000000000029','authenticated','authenticated','phase852-viewer@example.test','',now(),'{}','{}');

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES('92000000-0000-4000-8000-000000000028','Phase 8.5.2 Test Ltd','Phase 8.5.2 Test','GHS','GH','91000000-0000-4000-8000-000000000028');
SELECT private.seed_default_chart_of_accounts('92000000-0000-4000-8000-000000000028');

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '92000000-0000-4000-8000-000000000028',u.user_id,r.id,'active',now()
FROM (VALUES
 ('91000000-0000-4000-8000-000000000028'::uuid,'accountant'),
 ('91000000-0000-4000-8000-000000000029'::uuid,'viewer')
) u(user_id,role_code)
JOIN public.roles r ON r.code=u.role_code;

INSERT INTO public.business_parties(id,company_id,party_code,legal_name,is_customer,status,created_by)
VALUES('93000000-0000-4000-8000-000000000028','92000000-0000-4000-8000-000000000028','T852-CUST','Receipt Posting Customer',true,'active','91000000-0000-4000-8000-000000000028');

INSERT INTO public.fiscal_years(id,company_id,year_code,start_date,end_date,status,created_by)
VALUES('94000000-0000-4000-8000-000000000028','92000000-0000-4000-8000-000000000028','FY2026','2026-01-01','2026-12-31','open','91000000-0000-4000-8000-000000000028');
INSERT INTO public.accounting_periods(id,company_id,fiscal_year_id,period_number,period_name,start_date,end_date,status)
VALUES('95000000-0000-4000-8000-000000000028','92000000-0000-4000-8000-000000000028','94000000-0000-4000-8000-000000000028',1,'Full year','2026-01-01','2026-12-31','open');

INSERT INTO public.sales_receipts(id,company_id,customer_party_id,receipt_date,amount,payment_method,payment_account_id,created_by)
SELECT '96000000-0000-4000-8000-000000000028','92000000-0000-4000-8000-000000000028',
 '93000000-0000-4000-8000-000000000028',date '2026-06-15',125.1234,'cash',a.id,
 '91000000-0000-4000-8000-000000000028'
FROM public.chart_of_accounts a
WHERE a.company_id='92000000-0000-4000-8000-000000000028' AND a.account_code='1110';

INSERT INTO public.sales_receipts(id,company_id,customer_party_id,receipt_date,amount,payment_method,payment_account_id,created_by)
SELECT '96000000-0000-4000-8000-000000000029','92000000-0000-4000-8000-000000000028',
 '93000000-0000-4000-8000-000000000028',date '2027-01-15',50,'bank',a.id,
 '91000000-0000-4000-8000-000000000028'
FROM public.chart_of_accounts a
WHERE a.company_id='92000000-0000-4000-8000-000000000028' AND a.account_code='1120';

SELECT extensions.ok(
 has_function_privilege('authenticated','public.post_sales_receipt(uuid,uuid)','EXECUTE'),
 'authenticated users can call the controlled receipt posting RPC'
);
SELECT extensions.is(
 (SELECT status FROM public.sales_receipts WHERE id='96000000-0000-4000-8000-000000000028'),
 'draft','new receipt remains a non-posting draft before approval'
);

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000029',true);
SELECT extensions.throws_ok(
 $$ SELECT public.post_sales_receipt('92000000-0000-4000-8000-000000000028','96000000-0000-4000-8000-000000000028') $$,
 '42501','You do not have permission to post customer receipts for this company',
 'a viewer cannot post a customer receipt'
);
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000028',true);
SELECT extensions.throws_ok(
 $$ SELECT public.post_sales_receipt('92000000-0000-4000-8000-000000000028','96000000-0000-4000-8000-000000000029') $$,
 'P0001','No open accounting period covers the receipt date',
 'receipt posting is rejected outside an open accounting period'
);
SELECT extensions.lives_ok(
 $$ SELECT public.post_sales_receipt('92000000-0000-4000-8000-000000000028','96000000-0000-4000-8000-000000000028') $$,
 'an authorised accountant can post a valid receipt'
);
RESET ROLE;

SELECT extensions.is(
 (SELECT status FROM public.sales_receipts WHERE id='96000000-0000-4000-8000-000000000028'),
 'posted','receipt status changes to posted'
);
SELECT extensions.ok(
 (SELECT posted_journal_entry_id IS NOT NULL FROM public.sales_receipts WHERE id='96000000-0000-4000-8000-000000000028'),
 'posted receipt stores its journal link'
);
SELECT extensions.is(
 (SELECT status FROM public.journal_entries WHERE id=(SELECT posted_journal_entry_id FROM public.sales_receipts WHERE id='96000000-0000-4000-8000-000000000028')),
 'posted','receipt creates a posted journal entry'
);
SELECT extensions.is(
 (SELECT source_module||':'||source_type||':'||source_id::text FROM public.journal_entries
  WHERE id=(SELECT posted_journal_entry_id FROM public.sales_receipts WHERE id='96000000-0000-4000-8000-000000000028')),
 'sales_receipts:customer_receipt:96000000-0000-4000-8000-000000000028',
 'receipt journal is linked to its source receipt'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.journal_lines WHERE journal_entry_id=(SELECT posted_journal_entry_id FROM public.sales_receipts WHERE id='96000000-0000-4000-8000-000000000028')),
 2,'receipt posts exactly two journal lines'
);
SELECT extensions.is(
 (SELECT l.debit FROM public.journal_lines l JOIN public.chart_of_accounts a ON a.company_id=l.company_id AND a.id=l.account_id
  WHERE l.journal_entry_id=(SELECT posted_journal_entry_id FROM public.sales_receipts WHERE id='96000000-0000-4000-8000-000000000028')
    AND a.account_code='1110'),
 125.1234::numeric,'receipt debits the selected Cash on Hand account'
);
SELECT extensions.is(
 (SELECT l.credit FROM public.journal_lines l JOIN public.chart_of_accounts a ON a.company_id=l.company_id AND a.id=l.account_id
  WHERE l.journal_entry_id=(SELECT posted_journal_entry_id FROM public.sales_receipts WHERE id='96000000-0000-4000-8000-000000000028')
    AND a.account_code='1140'),
 125.1234::numeric,'receipt credits Trade Receivables'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.journal_lines l JOIN public.chart_of_accounts a ON a.company_id=l.company_id AND a.id=l.account_id
  WHERE l.journal_entry_id=(SELECT posted_journal_entry_id FROM public.sales_receipts WHERE id='96000000-0000-4000-8000-000000000028')
    AND a.account_type='revenue'),
 0,'receipt posting does not recognise revenue'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.sales_receipt_status_history WHERE receipt_id='96000000-0000-4000-8000-000000000028'),
 2,'receipt history records draft and posted transitions'
);
SELECT extensions.is(
 (SELECT note FROM public.sales_receipt_status_history WHERE receipt_id='96000000-0000-4000-8000-000000000028' AND to_status='posted'),
 'Receipt posted to the general ledger','posted transition is described in immutable history'
);

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000028',true);
SELECT extensions.is(
 public.post_sales_receipt('92000000-0000-4000-8000-000000000028','96000000-0000-4000-8000-000000000028'),
 (SELECT journal_number FROM public.journal_entries WHERE id=(SELECT posted_journal_entry_id FROM public.sales_receipts WHERE id='96000000-0000-4000-8000-000000000028')),
 'repeating receipt posting returns the original journal number'
);
RESET ROLE;
SELECT extensions.throws_ok(
 $$ UPDATE public.sales_receipts SET status='draft' WHERE id='96000000-0000-4000-8000-000000000028' $$,
 '42501','Receipt status can only change through the controlled receipt lifecycle',
 'posted receipt status cannot be directly changed'
);
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000028',true);
SELECT extensions.throws_ok(
 $$ SELECT public.reverse_journal_entry(
   (SELECT posted_journal_entry_id FROM public.sales_receipts WHERE id='96000000-0000-4000-8000-000000000028'),
   date '2026-06-20','Manual reversal outside receipt cancellation') $$,
 '42501','Customer receipt journals can only be reversed through receipt cancellation',
 'generic journal reversal cannot bypass receipt cancellation'
);
RESET ROLE;

SELECT extensions.is(
 (SELECT count(*)::integer FROM public.journal_entries
  WHERE company_id='92000000-0000-4000-8000-000000000028'
    AND source_module='sales_receipts' AND source_type='customer_receipt'
    AND source_id='96000000-0000-4000-8000-000000000028'),
 1,'repeated posting creates exactly one receipt journal'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.audit_logs
  WHERE company_id='92000000-0000-4000-8000-000000000028'
    AND entity_table='sales_receipts' AND entity_id='96000000-0000-4000-8000-000000000028'
    AND action='sales_receipt.posted'),
 1,'successful receipt posting creates one audit event'
);

SELECT * FROM extensions.finish();
ROLLBACK;
