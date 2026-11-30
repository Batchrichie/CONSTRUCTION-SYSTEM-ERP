BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(25);

INSERT INTO auth.users(
 id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data
) VALUES
 ('91000000-0000-4000-8000-000000000014','authenticated','authenticated','phase84-accountant@example.test','',now(),'{}','{}'),
 ('91000000-0000-4000-8000-000000000015','authenticated','authenticated','phase84-viewer@example.test','',now(),'{}','{}');

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES('92000000-0000-4000-8000-000000000014','Phase 8.4 Test Ltd','Phase 8.4 Test','GHS','GH','91000000-0000-4000-8000-000000000014');

SELECT private.seed_default_chart_of_accounts('92000000-0000-4000-8000-000000000014');

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '92000000-0000-4000-8000-000000000014',u.user_id,r.id,'active',now()
FROM (VALUES
 ('91000000-0000-4000-8000-000000000014'::uuid,'accountant'),
 ('91000000-0000-4000-8000-000000000015'::uuid,'viewer')
) u(user_id,role_code)
JOIN public.roles r ON r.code=u.role_code;

INSERT INTO public.business_parties(id,company_id,party_code,legal_name,is_customer,status,created_by)
VALUES('93000000-0000-4000-8000-000000000014','92000000-0000-4000-8000-000000000014','T84-CUST','Phase 8.4 Customer',true,'active','91000000-0000-4000-8000-000000000014');

INSERT INTO public.fiscal_years(id,company_id,year_code,start_date,end_date,status,created_by)
VALUES('94000000-0000-4000-8000-000000000014','92000000-0000-4000-8000-000000000014','FY2026','2026-01-01','2026-12-31','open','91000000-0000-4000-8000-000000000014');
INSERT INTO public.accounting_periods(id,company_id,fiscal_year_id,period_number,period_name,start_date,end_date,status)
VALUES('95000000-0000-4000-8000-000000000014','92000000-0000-4000-8000-000000000014','94000000-0000-4000-8000-000000000014',1,'January','2026-01-01','2026-01-31','open');

CREATE TEMP TABLE _phase84_invoices(kind text PRIMARY KEY, invoice_id uuid NOT NULL);
INSERT INTO public.sales_invoices(company_id,customer_party_id,title,invoice_date,currency_code,tax_amount,created_by)
VALUES
 ('92000000-0000-4000-8000-000000000014','93000000-0000-4000-8000-000000000014','Valid zero-tax invoice','2026-01-15','GHS',0,'91000000-0000-4000-8000-000000000014'),
 ('92000000-0000-4000-8000-000000000014','93000000-0000-4000-8000-000000000014','Tax invoice held for configuration','2026-01-15','GHS',15,'91000000-0000-4000-8000-000000000014'),
 ('92000000-0000-4000-8000-000000000014','93000000-0000-4000-8000-000000000014','Foreign currency invoice','2026-01-15','USD',0,'91000000-0000-4000-8000-000000000014'),
 ('92000000-0000-4000-8000-000000000014','93000000-0000-4000-8000-000000000014','No open period invoice','2027-01-15','GHS',0,'91000000-0000-4000-8000-000000000014');

INSERT INTO _phase84_invoices(kind,invoice_id)
SELECT CASE title
 WHEN 'Valid zero-tax invoice' THEN 'valid'
 WHEN 'Tax invoice held for configuration' THEN 'tax'
 WHEN 'Foreign currency invoice' THEN 'foreign'
 ELSE 'closed_period' END,id
FROM public.sales_invoices
WHERE company_id='92000000-0000-4000-8000-000000000014';
GRANT SELECT ON _phase84_invoices TO authenticated;

INSERT INTO public.sales_invoice_items(company_id,invoice_id,line_number,description,unit,quantity,unit_rate)
SELECT '92000000-0000-4000-8000-000000000014',invoice_id,1,'Measured construction work','m2',2,100
FROM _phase84_invoices;

SELECT extensions.ok(
 has_function_privilege('authenticated','public.issue_sales_invoice(uuid,uuid)','EXECUTE')
 AND has_function_privilege('authenticated','public.cancel_sales_invoice(uuid,uuid,date,text)','EXECUTE'),
 'authenticated users can call the controlled issue and cancellation RPCs'
);

SELECT extensions.ok(
 (SELECT is_control_account AND NOT allow_manual_journal FROM public.chart_of_accounts
  WHERE company_id='92000000-0000-4000-8000-000000000014' AND account_code='1140'),
 'Trade Receivables remains a restricted control account'
);

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000015',true);
SELECT extensions.throws_ok(
 $$ SELECT public.issue_sales_invoice('92000000-0000-4000-8000-000000000014',
      (SELECT invoice_id FROM _phase84_invoices WHERE kind='valid')) $$,
 '42501','You do not have permission to issue invoices for this company',
 'a viewer cannot issue an invoice'
);
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000014',true);

SELECT extensions.throws_ok(
 $$ SELECT public.issue_sales_invoice('92000000-0000-4000-8000-000000000014',
      (SELECT invoice_id FROM _phase84_invoices WHERE kind='tax')) $$,
 '22023','Tax-bearing invoices cannot be issued until effective-dated tax configuration and tax account mapping are available',
 'tax-bearing invoices remain blocked until tax rules and account mapping exist'
);

SELECT extensions.throws_ok(
 $$ SELECT public.issue_sales_invoice('92000000-0000-4000-8000-000000000014',
      (SELECT invoice_id FROM _phase84_invoices WHERE kind='foreign')) $$,
 '22023','Invoice currency must match the company base currency until foreign-currency receivables are supported',
 'foreign-currency invoices cannot be posted at an assumed exchange rate'
);

SELECT extensions.throws_ok(
 $$ SELECT public.issue_sales_invoice('92000000-0000-4000-8000-000000000014',
      (SELECT invoice_id FROM _phase84_invoices WHERE kind='closed_period')) $$,
 'P0001','No open accounting period covers the invoice date',
 'invoice issue is rejected when its invoice date is outside an open period'
);

SELECT extensions.lives_ok(
 $$ SELECT public.issue_sales_invoice('92000000-0000-4000-8000-000000000014',
      (SELECT invoice_id FROM _phase84_invoices WHERE kind='valid')) $$,
 'an authorised accountant can issue a valid zero-tax invoice'
);
RESET ROLE;

SELECT extensions.is(
 (SELECT status FROM public.sales_invoices WHERE id=(SELECT invoice_id FROM _phase84_invoices WHERE kind='valid')),
 'issued','invoice status changes to issued'
);
SELECT extensions.ok(
 (SELECT issued_journal_entry_id IS NOT NULL FROM public.sales_invoices
  WHERE id=(SELECT invoice_id FROM _phase84_invoices WHERE kind='valid')),
 'issued invoice stores its posted journal link'
);
SELECT extensions.is(
 (SELECT status FROM public.journal_entries WHERE id=(
   SELECT issued_journal_entry_id FROM public.sales_invoices
   WHERE id=(SELECT invoice_id FROM _phase84_invoices WHERE kind='valid'))),
 'posted','issue creates a posted journal entry'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.journal_lines WHERE journal_entry_id=(
   SELECT issued_journal_entry_id FROM public.sales_invoices
   WHERE id=(SELECT invoice_id FROM _phase84_invoices WHERE kind='valid'))),
 2,'issue creates exactly two balanced journal lines'
);
SELECT extensions.is(
 (SELECT l.debit FROM public.journal_lines l
  JOIN public.chart_of_accounts a ON a.company_id=l.company_id AND a.id=l.account_id
  WHERE l.journal_entry_id=(SELECT issued_journal_entry_id FROM public.sales_invoices
    WHERE id=(SELECT invoice_id FROM _phase84_invoices WHERE kind='valid'))
    AND a.account_code='1140'),
 200::numeric,'issue debits Trade Receivables for the invoice total'
);
SELECT extensions.is(
 (SELECT l.credit FROM public.journal_lines l
  JOIN public.chart_of_accounts a ON a.company_id=l.company_id AND a.id=l.account_id
  WHERE l.journal_entry_id=(SELECT issued_journal_entry_id FROM public.sales_invoices
    WHERE id=(SELECT invoice_id FROM _phase84_invoices WHERE kind='valid'))
    AND a.account_code='2160'),
 200::numeric,'issue credits Contract Liabilities for billed consideration'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.journal_lines l
  JOIN public.chart_of_accounts a ON a.company_id=l.company_id AND a.id=l.account_id
  WHERE l.journal_entry_id=(SELECT issued_journal_entry_id FROM public.sales_invoices
    WHERE id=(SELECT invoice_id FROM _phase84_invoices WHERE kind='valid'))
    AND a.account_type='revenue'),
 0,'invoice issue does not recognise construction or other revenue'
);

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000014',true);
SELECT extensions.is(
 public.issue_sales_invoice('92000000-0000-4000-8000-000000000014',
   (SELECT invoice_id FROM _phase84_invoices WHERE kind='valid')),
 (SELECT journal_number FROM public.journal_entries WHERE id=(
   SELECT issued_journal_entry_id FROM public.sales_invoices
   WHERE id=(SELECT invoice_id FROM _phase84_invoices WHERE kind='valid'))),
 'repeating issue returns the original journal number'
);
SELECT extensions.throws_ok(
 $$ SELECT public.cancel_sales_invoice('92000000-0000-4000-8000-000000000014',
   (SELECT invoice_id FROM _phase84_invoices WHERE kind='valid'),date '2026-01-20','') $$,
 '22023','A cancellation date and reason of at least three characters are required',
 'cancellation requires a meaningful reason'
);
SELECT extensions.throws_ok(
 $$ SELECT public.reverse_journal_entry(
   (SELECT issued_journal_entry_id FROM public.sales_invoices
    WHERE id=(SELECT invoice_id FROM _phase84_invoices WHERE kind='valid')),
   date '2026-01-20','Manual reversal outside invoice cancellation') $$,
 'P0001','Sales invoice journals can only be reversed through invoice cancellation',
 'generic journal reversal cannot bypass the invoice cancellation lifecycle'
);

SELECT extensions.lives_ok(
 $$ SELECT public.cancel_sales_invoice('92000000-0000-4000-8000-000000000014',
   (SELECT invoice_id FROM _phase84_invoices WHERE kind='valid'),date '2026-01-20','Client billing cancelled') $$,
 'an authorised accountant can cancel an issued invoice through reversal'
);
RESET ROLE;

SELECT extensions.is(
 (SELECT status FROM public.sales_invoices WHERE id=(SELECT invoice_id FROM _phase84_invoices WHERE kind='valid')),
 'cancelled','cancelled invoice retains its cancelled status'
);
SELECT extensions.is(
 (SELECT status FROM public.journal_entries WHERE id=(
   SELECT issued_journal_entry_id FROM public.sales_invoices
   WHERE id=(SELECT invoice_id FROM _phase84_invoices WHERE kind='valid'))),
 'reversed','cancellation marks the original posted journal reversed'
);
SELECT extensions.ok(
 (SELECT cancellation_journal_entry_id IS NOT NULL FROM public.sales_invoices
  WHERE id=(SELECT invoice_id FROM _phase84_invoices WHERE kind='valid')),
 'cancelled invoice links to its reversal journal'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.journal_lines
  WHERE journal_entry_id=(SELECT cancellation_journal_entry_id FROM public.sales_invoices
    WHERE id=(SELECT invoice_id FROM _phase84_invoices WHERE kind='valid'))),
 2,'reversal journal preserves both opposite journal lines'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.sales_invoice_status_history
  WHERE invoice_id=(SELECT invoice_id FROM _phase84_invoices WHERE kind='valid')),
 3,'invoice status history records draft, issued and cancelled transitions'
);
SELECT extensions.is(
 (SELECT note FROM public.sales_invoice_status_history
  WHERE invoice_id=(SELECT invoice_id FROM _phase84_invoices WHERE kind='valid')
    AND to_status='cancelled'),
 'Client billing cancelled','cancellation reason is preserved in immutable status history'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.journal_entries
  WHERE company_id='92000000-0000-4000-8000-000000000014'
    AND source_type='invoice_issue'),
 1,'invoice issue creates exactly one source-linked journal'
);

SELECT * FROM extensions.finish();
ROLLBACK;
