BEGIN;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA extensions;
SELECT extensions.plan(19);

INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data)
VALUES
 ('91000000-0000-4000-8000-000000000062','authenticated','authenticated','phase862-accountant@example.test','',now(),'{}','{}'),
 ('91000000-0000-4000-8000-000000000063','authenticated','authenticated','phase862-viewer@example.test','',now(),'{}','{}');

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES('92000000-0000-4000-8000-000000000062','Phase 8.6.2 Test Ltd','Phase 8.6.2 Test','GHS','GH','91000000-0000-4000-8000-000000000062');
SELECT private.seed_default_chart_of_accounts('92000000-0000-4000-8000-000000000062');

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '92000000-0000-4000-8000-000000000062',u.user_id,r.id,'active',now()
FROM (VALUES
 ('91000000-0000-4000-8000-000000000062'::uuid,'accountant'),
 ('91000000-0000-4000-8000-000000000063'::uuid,'viewer')
) u(user_id,role_code) JOIN public.roles r ON r.code=u.role_code;

INSERT INTO public.business_parties(id,company_id,party_code,legal_name,is_customer,status,created_by)
VALUES('93000000-0000-4000-8000-000000000062','92000000-0000-4000-8000-000000000062','T862-C1','Credit Note Customer',true,'active','91000000-0000-4000-8000-000000000062');

INSERT INTO public.fiscal_years(id,company_id,year_code,start_date,end_date,status,created_by)
VALUES('94000000-0000-4000-8000-000000000062','92000000-0000-4000-8000-000000000062','FY2026','2026-01-01','2026-12-31','open','91000000-0000-4000-8000-000000000062');
INSERT INTO public.accounting_periods(id,company_id,fiscal_year_id,period_number,period_name,start_date,end_date,status)
VALUES('95000000-0000-4000-8000-000000000062','92000000-0000-4000-8000-000000000062','94000000-0000-4000-8000-000000000062',1,'Full year','2026-01-01','2026-12-31','open');

INSERT INTO public.sales_invoices(id,company_id,customer_party_id,title,invoice_date,currency_code,tax_amount,created_by)
VALUES('96000000-0000-4000-8000-000000000062','92000000-0000-4000-8000-000000000062','93000000-0000-4000-8000-000000000062','Original issued invoice','2026-06-01','GHS',0,'91000000-0000-4000-8000-000000000062');
INSERT INTO public.sales_invoice_items(company_id,invoice_id,line_number,description,unit,quantity,unit_rate)
VALUES('92000000-0000-4000-8000-000000000062','96000000-0000-4000-8000-000000000062',1,'Construction work','item',1,500);

SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000062',true);
SELECT public.issue_sales_invoice('92000000-0000-4000-8000-000000000062','96000000-0000-4000-8000-000000000062');

CREATE TEMP TABLE _phase862_notes(kind text PRIMARY KEY,id uuid NOT NULL);
WITH n AS (
 INSERT INTO public.sales_credit_notes(company_id,invoice_id,customer_party_id,credit_note_date,currency_code,reason,created_by)
 VALUES
  ('92000000-0000-4000-8000-000000000062','96000000-0000-4000-8000-000000000062','93000000-0000-4000-8000-000000000062','2026-06-10','GHS','Returned materials','91000000-0000-4000-8000-000000000062'),
  ('92000000-0000-4000-8000-000000000062','96000000-0000-4000-8000-000000000062','93000000-0000-4000-8000-000000000062','2026-06-11','GHS','Additional returned materials','91000000-0000-4000-8000-000000000062'),
  ('92000000-0000-4000-8000-000000000062','96000000-0000-4000-8000-000000000062','93000000-0000-4000-8000-000000000062','2027-01-15','GHS','Out of period credit','91000000-0000-4000-8000-000000000062')
 RETURNING id,credit_note_date
)
INSERT INTO _phase862_notes
SELECT CASE credit_note_date WHEN '2026-06-10' THEN 'valid' WHEN '2026-06-11' THEN 'over' ELSE 'closed' END,id FROM n;

INSERT INTO public.sales_credit_note_items(company_id,credit_note_id,line_number,description,unit,quantity,unit_rate)
SELECT '92000000-0000-4000-8000-000000000062',id,1,
 CASE kind WHEN 'valid' THEN 'Returned materials' WHEN 'over' THEN 'Additional returned materials' ELSE 'Out of period' END,
 'item',1,CASE kind WHEN 'valid' THEN 300 ELSE 250 END
FROM _phase862_notes;

SELECT extensions.ok(
 has_function_privilege('authenticated','public.issue_sales_credit_note(uuid,uuid)','EXECUTE'),
 'authenticated users can call the controlled credit-note issue RPC'
);
SELECT extensions.ok(
 has_function_privilege('authenticated','private.issue_sales_credit_note(uuid,uuid)','EXECUTE') IS FALSE,
 'authenticated users cannot directly execute the private issue implementation'
);

SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000063',true);
SELECT extensions.throws_ok(
 $$ SELECT public.issue_sales_credit_note('92000000-0000-4000-8000-000000000062',
      (SELECT id FROM _phase862_notes WHERE kind='valid')) $$,
 '42501','You do not have permission to issue credit notes for this company',
 'a viewer cannot issue a credit note'
);

SELECT set_config('request.jwt.claim.sub','91000000-0000-4000-8000-000000000062',true);
SELECT extensions.lives_ok(
 $$ SELECT public.issue_sales_credit_note('92000000-0000-4000-8000-000000000062',
      (SELECT id FROM _phase862_notes WHERE kind='valid')) $$,
 'an authorised accountant can issue a valid credit note in an open period'
);

SELECT extensions.is(
 (SELECT status FROM public.sales_credit_notes WHERE id=(SELECT id FROM _phase862_notes WHERE kind='valid')),
 'issued','successful issue changes the credit note status to issued'
);
SELECT extensions.ok(
 (SELECT issued_journal_entry_id IS NOT NULL FROM public.sales_credit_notes WHERE id=(SELECT id FROM _phase862_notes WHERE kind='valid')),
 'issued credit note stores its posted journal link'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.sales_credit_note_status_history WHERE credit_note_id=(SELECT id FROM _phase862_notes WHERE kind='valid')),
 2,'credit-note status history records both draft creation and issue'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.audit_logs
  WHERE company_id='92000000-0000-4000-8000-000000000062'
    AND action='sales_credit_note.issued'
    AND entity_id=(SELECT id::text FROM _phase862_notes WHERE kind='valid')),
 1,'credit-note issue writes one audit record'
);
SELECT extensions.is(
 (SELECT status FROM public.journal_entries WHERE id=(SELECT issued_journal_entry_id FROM public.sales_credit_notes WHERE id=(SELECT id FROM _phase862_notes WHERE kind='valid'))),
 'posted','credit-note issue creates a posted journal'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.journal_lines WHERE journal_entry_id=(SELECT issued_journal_entry_id FROM public.sales_credit_notes WHERE id=(SELECT id FROM _phase862_notes WHERE kind='valid'))),
 2,'credit-note issue creates exactly two journal lines'
);
SELECT extensions.is(
 (SELECT l.debit FROM public.journal_lines l JOIN public.chart_of_accounts a
   ON a.company_id=l.company_id AND a.id=l.account_id
  WHERE l.journal_entry_id=(SELECT issued_journal_entry_id FROM public.sales_credit_notes WHERE id=(SELECT id FROM _phase862_notes WHERE kind='valid'))
    AND a.account_code='2160'),
 300::numeric,'credit note debits Contract Liabilities'
);
SELECT extensions.is(
 (SELECT l.credit FROM public.journal_lines l JOIN public.chart_of_accounts a
   ON a.company_id=l.company_id AND a.id=l.account_id
  WHERE l.journal_entry_id=(SELECT issued_journal_entry_id FROM public.sales_credit_notes WHERE id=(SELECT id FROM _phase862_notes WHERE kind='valid'))
    AND a.account_code='1140'),
 300::numeric,'credit note credits Trade Receivables'
);
SELECT extensions.is(
 (SELECT count(*)::integer FROM public.journal_lines l
  JOIN public.chart_of_accounts a ON a.company_id=l.company_id AND a.id=l.account_id
  WHERE l.journal_entry_id=(SELECT issued_journal_entry_id FROM public.sales_credit_notes WHERE id=(SELECT id FROM _phase862_notes WHERE kind='valid'))
    AND a.account_type='revenue'),
 0,'credit-note issue does not recognise revenue'
);

SELECT extensions.is(
 public.issue_sales_credit_note('92000000-0000-4000-8000-000000000062',
   (SELECT id FROM _phase862_notes WHERE kind='valid')),
 (SELECT journal_number FROM public.journal_entries WHERE id=(SELECT issued_journal_entry_id FROM public.sales_credit_notes WHERE id=(SELECT id FROM _phase862_notes WHERE kind='valid'))),
 'repeating issue returns the original journal number'
);

SELECT extensions.throws_like(
 $$ SELECT public.issue_sales_credit_note('92000000-0000-4000-8000-000000000062',
      (SELECT id FROM _phase862_notes WHERE kind='over')) $$,
 '23514','%Credit note total exceeds the original invoice remaining creditable balance%',
 'combined issued credit notes cannot exceed the original invoice total'
);
SELECT extensions.throws_ok(
 $$ SELECT public.issue_sales_credit_note('92000000-0000-4000-8000-000000000062',
      (SELECT id FROM _phase862_notes WHERE kind='closed')) $$,
 'P0001','No open accounting period covers the credit note date',
 'credit-note issue is rejected when its date is outside an open period'
);
SELECT extensions.ok(
 (SELECT count(*)=0 FROM public.journal_entries
  WHERE company_id='92000000-0000-4000-8000-000000000062'
    AND source_module='sales_credit_notes' AND source_id=(SELECT id FROM _phase862_notes WHERE kind='over')),
 'rejected over-credit request creates no journal entry'
);
SELECT extensions.is(
 (SELECT status FROM public.sales_invoices WHERE id='96000000-0000-4000-8000-000000000062'),
 'issued','issuing a credit note does not rewrite the original invoice'
);

SELECT extensions.throws_ok(
 $$ SELECT public.cancel_sales_invoice('92000000-0000-4000-8000-000000000062',
      '96000000-0000-4000-8000-000000000062',date '2026-06-20','Cancel after credit') $$,
 '23514','An invoice with an issued credit note cannot be cancelled; use a separate adjustment workflow',
 'an invoice with an issued credit note cannot subsequently be cancelled'
);

RESET ROLE;
SELECT * FROM extensions.finish();
ROLLBACK;
