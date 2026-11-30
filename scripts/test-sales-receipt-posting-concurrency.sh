#!/usr/bin/env bash
set -Eeuo pipefail

# Two-session customer receipt posting race. Disposable local Supabase DB only.
DB_URL="${SUPABASE_DB_URL:-postgresql://postgres:postgres@127.0.0.1:54322/postgres}"
COMPANY_ID="92000000-0000-4000-8000-000000000085"
USER_ID="91000000-0000-4000-8000-000000000085"
PARTY_ID="93000000-0000-4000-8000-000000000085"
RECEIPT_ID="96000000-0000-4000-8000-000000000085"
FISCAL_YEAR_ID="94000000-0000-4000-8000-000000000085"
PERIOD_ID="95000000-0000-4000-8000-000000000085"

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
ALTER TABLE public.sales_receipt_status_history DISABLE TRIGGER USER;
DELETE FROM public.sales_receipt_status_history WHERE company_id='$COMPANY_ID';
ALTER TABLE public.sales_receipt_status_history ENABLE TRIGGER USER;
ALTER TABLE public.sales_receipts DISABLE TRIGGER USER;
DELETE FROM public.sales_receipts WHERE company_id='$COMPANY_ID';
ALTER TABLE public.sales_receipts ENABLE TRIGGER USER;
DELETE FROM public.journal_lines
 WHERE company_id='$COMPANY_ID'
   AND journal_entry_id IN (SELECT id FROM public.journal_entries WHERE company_id='$COMPANY_ID' AND source_id='$RECEIPT_ID');
DELETE FROM public.journal_entries WHERE company_id='$COMPANY_ID' AND source_id='$RECEIPT_ID';
DELETE FROM public.business_parties WHERE company_id='$COMPANY_ID' AND id='$PARTY_ID';
DELETE FROM public.chart_of_accounts WHERE company_id='$COMPANY_ID' AND parent_account_id IN (SELECT id FROM public.chart_of_accounts WHERE company_id='$COMPANY_ID' AND parent_account_id IS NOT NULL);
DELETE FROM public.chart_of_accounts WHERE company_id='$COMPANY_ID' AND parent_account_id IS NOT NULL;
DELETE FROM public.chart_of_accounts WHERE company_id='$COMPANY_ID';
DELETE FROM private.journal_number_counters WHERE company_id='$COMPANY_ID';
DELETE FROM public.accounting_periods WHERE company_id='$COMPANY_ID' AND id='$PERIOD_ID';
DELETE FROM public.fiscal_years WHERE company_id='$COMPANY_ID' AND id='$FISCAL_YEAR_ID';
DELETE FROM public.company_memberships WHERE company_id='$COMPANY_ID';
DELETE FROM private.company_reference_sequences WHERE company_id='$COMPANY_ID';
DELETE FROM public.companies WHERE id='$COMPANY_ID';
DELETE FROM auth.users WHERE id='$USER_ID';
SQL
  rm -f "$A_LOG" "$B_LOG"
}
trap cleanup EXIT

echo "Creating disposable company, customer, open period and draft receipt..."
psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 <<SQL
INSERT INTO auth.users(id,aud,role,email,encrypted_password,email_confirmed_at,created_at,updated_at)
VALUES('$USER_ID','authenticated','authenticated','phase852-receipt-race@example.test','test-password',now(),now(),now());

INSERT INTO public.companies(id,legal_name,display_name,base_currency,country_code,created_by)
VALUES('$COMPANY_ID','Phase 8.5 Receipt Race Ltd','Phase 8.5 Receipt Race','GHS','GH','$USER_ID');

SELECT private.seed_default_chart_of_accounts('$COMPANY_ID');

INSERT INTO public.company_memberships(company_id,user_id,role_id,status,joined_at)
SELECT '$COMPANY_ID','$USER_ID',id,'active',now() FROM public.roles WHERE code='accountant';

INSERT INTO public.business_parties(id,company_id,party_code,legal_name,is_customer,status,created_by)
VALUES('$PARTY_ID','$COMPANY_ID','T852-RACE','Receipt Race Customer',true,'active','$USER_ID');

INSERT INTO public.fiscal_years(id,company_id,year_code,start_date,end_date,status,created_by)
VALUES('$FISCAL_YEAR_ID','$COMPANY_ID','FY2026','2026-01-01','2026-12-31','open','$USER_ID');

INSERT INTO public.accounting_periods(id,company_id,fiscal_year_id,period_number,period_name,start_date,end_date,status)
VALUES('$PERIOD_ID','$COMPANY_ID','$FISCAL_YEAR_ID',1,'Full year','2026-01-01','2026-12-31','open');

INSERT INTO public.sales_receipts(id,company_id,customer_party_id,receipt_date,amount,payment_method,payment_account_id,created_by)
SELECT '$RECEIPT_ID','$COMPANY_ID','$PARTY_ID','2026-06-15',875.50,'cash',a.id,'$USER_ID'
FROM public.chart_of_accounts a
WHERE a.company_id='$COMPANY_ID' AND a.account_code='1110';
SQL

echo "Starting session A and holding the receipt row lock after posting..."
PGAPPNAME=phase852_receipt_holder psql "$DB_URL" -X -Atq -v ON_ERROR_STOP=1 >"$A_LOG" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','$USER_ID',true) IS NOT NULL;
SELECT public.post_sales_receipt('$COMPANY_ID','$RECEIPT_ID');
SELECT pg_sleep(8);
COMMIT;
SQL
A_PID=$!

holder_ready=0
for _ in $(seq 1 80); do
  if [[ "$(psql "$DB_URL" -X -Atq -c "SELECT count(*) FROM pg_stat_activity WHERE application_name='phase852_receipt_holder' AND wait_event='PgSleep'")" == "1" ]]; then
    holder_ready=1; break
  fi
  sleep 0.1
done
if [[ "$holder_ready" != "1" ]]; then
  echo "FAIL: session A did not reach its post-posting hold point."
  cat "$A_LOG"
  exit 1
fi

echo "Starting session B against the same draft receipt..."
PGAPPNAME=phase852_receipt_contender psql "$DB_URL" -X -Atq -v ON_ERROR_STOP=1 >"$B_LOG" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub','$USER_ID',true) IS NOT NULL;
SELECT public.post_sales_receipt('$COMPANY_ID','$RECEIPT_ID');
COMMIT;
SQL
B_PID=$!

contender_blocked=0
for _ in $(seq 1 60); do
  if [[ "$(psql "$DB_URL" -X -Atq -c "SELECT count(*) FROM pg_stat_activity WHERE application_name='phase852_receipt_contender' AND wait_event_type='Lock'")" == "1" ]]; then
    contender_blocked=1; break
  fi
  sleep 0.1
done
if [[ "$contender_blocked" != "1" ]]; then
  echo "FAIL: session B was not observed waiting on the receipt row lock."
  cat "$A_LOG" "$B_LOG"
  exit 1
fi

echo "Confirmed: the second posting request waits for the first transaction."
wait "$A_PID"; A_PID=""
wait "$B_PID"; B_PID=""

A_RESULT="$(grep -Eo 'JRN-[0-9]{4}-[0-9]{6}' "$A_LOG" | head -n 1 || true)"
B_RESULT="$(grep -Eo 'JRN-[0-9]{4}-[0-9]{6}' "$B_LOG" | head -n 1 || true)"
if [[ -z "$A_RESULT" || "$A_RESULT" != "$B_RESULT" ]]; then
  echo "FAIL: both sessions did not return the same journal number."
  cat "$A_LOG" "$B_LOG"
  exit 1
fi

RESULT="$(psql "$DB_URL" -X -Atq -v ON_ERROR_STOP=1 -c "
SELECT
 (SELECT count(*) FROM public.journal_entries
  WHERE company_id='$COMPANY_ID' AND source_module='sales_receipts'
    AND source_type='customer_receipt' AND source_id='$RECEIPT_ID')
 || ':' ||
 (SELECT count(*) FROM public.journal_lines l
  JOIN public.journal_entries j ON j.company_id=l.company_id AND j.id=l.journal_entry_id
  WHERE j.company_id='$COMPANY_ID' AND j.source_type='customer_receipt' AND j.source_id='$RECEIPT_ID')
 || ':' ||
 (SELECT status FROM public.sales_receipts WHERE company_id='$COMPANY_ID' AND id='$RECEIPT_ID');
")"

if [[ "$RESULT" != "1:2:posted" ]]; then
  echo "FAIL: expected one receipt journal, two journal lines and posted status (1:2:posted); got '$RESULT'."
  cat "$A_LOG" "$B_LOG"
  exit 1
fi

echo "PASS: concurrent posting calls both returned $A_RESULT."
echo "PASS: exactly one posted receipt journal and two journal lines were created."
echo "PASS: receipt status is posted; no duplicate cash or receivable entry was created."
