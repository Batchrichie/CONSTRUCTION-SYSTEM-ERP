#!/usr/bin/env bash
set -Eeuo pipefail

# Two-session credit-note application race. Disposable local Supabase DB only.
DB_URL="${SUPABASE_DB_URL:-postgresql://postgres:postgres@127.0.0.1:54322/postgres}"
COMPANY_ID="92000000-0000-4000-8000-000000000089"
USER_ID="91000000-0000-4000-8000-000000000089"
PARTY_ID="93000000-0000-4000-8000-000000000089"
INVOICE_ID="96000000-0000-4000-8000-000000000089"
CREDIT_NOTE_ID="98000000-0000-4000-8000-000000000089"
FY_ID="94000000-0000-4000-8000-000000000089"
PERIOD_ID="95000000-0000-4000-8000-000000000089"
A_LOG="$(mktemp)"
B_LOG="$(mktemp)"
A_PID=""
B_PID=""

cleanup() {
  for pid in "$A_PID" "$B_PID"; do
    if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  done
  psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 <<SQL >/dev/null
DELETE FROM public.audit_logs WHERE company_id='$COMPANY_ID';
ALTER TABLE public.sales_credit_note_allocations DISABLE TRIGGER USER;
DELETE FROM public.sales_credit_note_allocations WHERE company_id='$COMPANY_ID';
ALTER TABLE public.sales_credit_note_allocations ENABLE TRIGGER USER;
ALTER TABLE public.sales_credit_notes DISABLE TRIGGER USER;
UPDATE public.sales_credit_notes SET issued_journal_entry_id=NULL WHERE company_id='$COMPANY_ID';
ALTER TABLE public.sales_credit_note_items DISABLE TRIGGER USER;
DELETE FROM public.sales_credit_note_items WHERE company_id='$COMPANY_ID';
ALTER TABLE public.sales_credit_note_items ENABLE TRIGGER USER;
DELETE FROM public.sales_credit_note_status_history WHERE company_id='$COMPANY_ID';
DELETE FROM public.sales_credit_notes WHERE company_id='$COMPANY_ID';
ALTER TABLE public.sales_credit_notes ENABLE TRIGGER USER;
UPDATE public.sales_invoices SET issued_journal_entry_id=NULL,cancellation_journal_entry_id=NULL WHERE company_id='$COMPANY_ID';
ALTER TABLE public.sales_invoice_status_history DISABLE TRIGGER USER;
DELETE FROM public.sales_invoice_status_history WHERE company_id='$COMPANY_ID';
ALTER TABLE public.sales_invoice_status_history ENABLE TRIGGER USER;
ALTER TABLE public.sales_invoice_items DISABLE TRIGGER USER;
DELETE FROM public.sales_invoice_items WHERE company_id='$COMPANY_ID';
ALTER TABLE public.sales_invoice_items ENABLE TRIGGER USER;
ALTER TABLE public.sales_invoices DISABLE TRIGGER USER;
DELETE FROM public.sales_invoices WHERE company_id='$COMPANY_ID';
ALTER TABLE public.sales_invoices ENABLE TRIGGER USER;
DELETE FROM public.journal_lines WHERE company_id='$COMPANY_ID';
DELETE FROM public.journal_entries WHERE company_id='$COMPANY_ID';
DELETE FROM public.business_parties WHERE company_id='$COMPANY_ID';
DELETE FROM public.chart_of_accounts WHERE company_id='$COMPANY_ID' AND parent_account_id IN
 (SELECT id FROM public.chart_of_accounts WHERE company_id='$COMPANY_ID' AND parent_account_id IS NOT NULL);
DELETE FROM public.chart_of_accounts WHERE company_id='$COMPANY_ID' AND parent_account_id IS NOT NULL;
DELETE FROM public.chart_of_accounts WHERE company_id='$COMPANY_ID';
DELETE FROM private.journal_number_counters WHERE company_id='$COMPANY_ID';
DELETE FROM public.accounting_periods WHERE company_id='$COMPANY_ID';
DELETE FROM public.fiscal_years WHERE company_id='$COMPANY_ID';
DELETE FROM public.company_memberships WHERE company_id='$COMPANY_ID';
DELETE FROM private.company_reference_sequences WHERE company_id='$COMPANY_ID';
DELETE FROM public.companies WHERE id='$COMPANY_ID';
DELETE FROM auth.users WHERE id='$USER_ID';
SQL
  rm -f "$A_LOG" "$B_LOG"
}
trap cleanup EXIT

echo "Creating a GHS 100 issued invoice and a GHS 50 issued credit note..."
psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 <<SQL
INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,created_at,updated_at)
VALUES('$USER_ID','authenticated','authenticated','phase863-credit-race@example.test','test-password',now(),now(),now());
INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES('$COMPANY_ID','Phase 8.6 Credit Application Race Ltd','Phase 8.6 Credit Application Race','GHS','GH','$USER_ID');
SELECT private.seed_default_chart_of_accounts('$COMPANY_ID');
INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '$COMPANY_ID','$USER_ID',id,'active',now() FROM public.roles WHERE code='accountant';
INSERT INTO public.business_parties(id,company_id,party_code,legal_name,is_customer,status,created_by)
VALUES('$PARTY_ID','$COMPANY_ID','T863-RACE','Credit Application Race Customer',true,'active','$USER_ID');
INSERT INTO public.fiscal_years(id,company_id,year_code,start_date,end_date,status,created_by)
VALUES('$FY_ID','$COMPANY_ID','FY2026','2026-01-01','2026-12-31','open','$USER_ID');
INSERT INTO public.accounting_periods(id,company_id,fiscal_year_id,period_number,period_name,start_date,end_date,status)
VALUES('$PERIOD_ID','$COMPANY_ID','$FY_ID',1,'Full year','2026-01-01','2026-12-31','open');
INSERT INTO public.sales_invoices(id,company_id,customer_party_id,title,invoice_date,currency_code,tax_amount,created_by)
VALUES('$INVOICE_ID','$COMPANY_ID','$PARTY_ID','Credit application race invoice','2026-06-01','GHS',0,'$USER_ID');
INSERT INTO public.sales_invoice_items(company_id,invoice_id,line_number,description,unit,quantity,unit_rate)
VALUES('$COMPANY_ID','$INVOICE_ID',1,'Construction work','item',1,100);
SQL

psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 <<SQL
SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','$USER_ID',false);
SELECT public.issue_sales_invoice('$COMPANY_ID','$INVOICE_ID');
INSERT INTO public.sales_credit_notes(id,company_id,invoice_id,customer_party_id,credit_note_date,currency_code,reason,created_by)
VALUES('$CREDIT_NOTE_ID','$COMPANY_ID','$INVOICE_ID','$PARTY_ID','2026-06-10','GHS','Credit application concurrency test','$USER_ID');
INSERT INTO public.sales_credit_note_items(company_id,credit_note_id,line_number,description,unit,quantity,unit_rate)
VALUES('$COMPANY_ID','$CREDIT_NOTE_ID',1,'Credit adjustment','item',1,50);
SELECT public.issue_sales_credit_note('$COMPANY_ID','$CREDIT_NOTE_ID');
RESET ROLE;
SQL

echo "Session A applies GHS 30 and holds the original invoice lock..."
PGAPPNAME=phase863_credit_holder psql "$DB_URL" -X -Atq -v ON_ERROR_STOP=1 >"$A_LOG" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','$USER_ID',true) IS NOT NULL;
SELECT public.allocate_sales_credit_note('$COMPANY_ID','$CREDIT_NOTE_ID',30,'phase863-credit-race-a');
SELECT pg_sleep(8);
COMMIT;
SQL
A_PID=$!

holder_ready=0
for _ in $(seq 1 80); do
  if [[ "$(psql "$DB_URL" -X -Atq -c "SELECT count(*) FROM pg_stat_activity WHERE application_name='phase863_credit_holder' AND wait_event='PgSleep'")" == "1" ]]; then
    holder_ready=1; break
  fi
  sleep 0.1
done
if [[ "$holder_ready" != "1" ]]; then
  echo "FAIL: session A did not reach its application hold point."
  cat "$A_LOG"
  exit 1
fi

echo "Session B attempts another GHS 30 application against the same credit note..."
PGAPPNAME=phase863_credit_contender psql "$DB_URL" -X -Atq -v ON_ERROR_STOP=1 >"$B_LOG" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','$USER_ID',true) IS NOT NULL;
SELECT public.allocate_sales_credit_note('$COMPANY_ID','$CREDIT_NOTE_ID',30,'phase863-credit-race-b');
COMMIT;
SQL
B_PID=$!

contender_blocked=0
for _ in $(seq 1 60); do
  if [[ "$(psql "$DB_URL" -X -Atq -c "SELECT count(*) FROM pg_stat_activity WHERE application_name='phase863_credit_contender' AND wait_event_type='Lock'")" == "1" ]]; then
    contender_blocked=1; break
  fi
  sleep 0.1
done
if [[ "$contender_blocked" != "1" ]]; then
  echo "FAIL: session B was not observed waiting on the original invoice row lock."
  cat "$A_LOG" "$B_LOG"
  exit 1
fi

wait "$A_PID"; A_PID=""
set +e
wait "$B_PID"
B_STATUS=$?
set -e
B_PID=""

if [[ "$B_STATUS" -eq 0 ]] || ! grep -q "Application exceeds the credit note unapplied balance" "$B_LOG"; then
  echo "FAIL: second application was not rejected for exceeding the remaining credit note balance."
  cat "$A_LOG" "$B_LOG"
  exit 1
fi

RESULT="$(psql "$DB_URL" -X -Atq -v ON_ERROR_STOP=1 -c "
SELECT
 (SELECT count(*) FROM public.sales_credit_note_allocations WHERE company_id='$COMPANY_ID' AND credit_note_id='$CREDIT_NOTE_ID')
 || ':' ||
 (SELECT coalesce(sum(amount),0) FROM public.sales_credit_note_allocations WHERE company_id='$COMPANY_ID' AND credit_note_id='$CREDIT_NOTE_ID')
 || ':' ||
 (SELECT unapplied_amount FROM public.sales_credit_note_balances WHERE company_id='$COMPANY_ID' AND credit_note_id='$CREDIT_NOTE_ID')
 || ':' ||
 (SELECT outstanding_amount FROM public.sales_invoice_balances WHERE company_id='$COMPANY_ID' AND invoice_id='$INVOICE_ID');
")"

if [[ "$RESULT" != "1:30.0000:20.0000:70.0000" ]]; then
  echo "FAIL: expected one application of 30, unapplied credit 20 and invoice outstanding 70; got '$RESULT'."
  cat "$A_LOG" "$B_LOG"
  exit 1
fi

echo "PASS: original-invoice row locking serialized competing credit-note applications."
echo "PASS: only one GHS 30 application was recorded; the second GHS 30 request was rejected."
echo "PASS: GHS 20 remains unapplied and the invoice outstanding balance is GHS 70."
