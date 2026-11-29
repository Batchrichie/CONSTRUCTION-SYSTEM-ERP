#!/usr/bin/env bash
set -Eeuo pipefail

# Two-session approved-estimate conversion race test. This script must run only
# against the disposable local Supabase database started by GitHub Actions.
DB_URL="${SUPABASE_DB_URL:-postgresql://postgres:postgres@127.0.0.1:54322/postgres}"
COMPANY_ID="92000000-0000-4000-8000-000000000018"
USER_ID="91000000-0000-4000-8000-000000000018"
PARTY_ID="93000000-0000-4000-8000-000000000018"
ESTIMATE_ID="94000000-0000-4000-8000-000000000018"
ITEM_ID="98000000-0000-4000-8000-000000000018"

A_LOG="$(mktemp)"
B_LOG="$(mktemp)"
A_PID=""
B_PID=""

cleanup() {
  for pid in "$A_PID" "$B_PID"; do
    if [[ -n "$pid" ]]; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done

  psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 <<SQL >/dev/null
DELETE FROM public.sales_invoice_items
 WHERE invoice_id IN (
   SELECT id FROM public.sales_invoices
   WHERE company_id = '$COMPANY_ID' AND estimate_id = '$ESTIMATE_ID'
 );
DELETE FROM public.sales_invoice_status_history
 WHERE invoice_id IN (
   SELECT id FROM public.sales_invoices
   WHERE company_id = '$COMPANY_ID' AND estimate_id = '$ESTIMATE_ID'
 );
DELETE FROM public.sales_invoices
 WHERE company_id = '$COMPANY_ID' AND estimate_id = '$ESTIMATE_ID';
DELETE FROM public.estimate_items WHERE id = '$ITEM_ID';
DELETE FROM public.estimate_status_history WHERE estimate_id = '$ESTIMATE_ID';
DELETE FROM public.estimates WHERE id = '$ESTIMATE_ID';
DELETE FROM public.business_parties WHERE id = '$PARTY_ID';
DELETE FROM public.company_memberships WHERE company_id = '$COMPANY_ID';
DELETE FROM private.company_reference_sequences WHERE company_id = '$COMPANY_ID';
DELETE FROM public.companies WHERE id = '$COMPANY_ID';
DELETE FROM auth.users WHERE id = '$USER_ID';
SQL
  rm -f "$A_LOG" "$B_LOG"
}
trap cleanup EXIT

echo "Creating fixtures in the disposable local database..."
psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 <<SQL
INSERT INTO auth.users (
  id, aud, role, email, encrypted_password,
  email_confirmed_at, created_at, updated_at
) VALUES (
  '$USER_ID', 'authenticated', 'authenticated',
  'phase83-conversion-concurrency@example.test', 'test-password', now(), now(), now()
);

INSERT INTO public.companies (
  id, legal_name, display_name, base_currency, country_code, created_by
) VALUES (
  '$COMPANY_ID', 'Phase 8.3 Conversion Concurrency Ltd',
  'Phase 8.3 Conversion Concurrency', 'GHS', 'GH', '$USER_ID'
);

INSERT INTO public.company_memberships (company_id, user_id, role_id, status, joined_at)
SELECT '$COMPANY_ID', '$USER_ID', id, 'active', now()
FROM public.roles WHERE code = 'accountant';

INSERT INTO public.business_parties (
  id, company_id, party_code, legal_name, is_customer, status, created_by
) VALUES (
  '$PARTY_ID', '$COMPANY_ID', 'T83-CONC',
  'Conversion Concurrency Customer', true, 'active', '$USER_ID'
);

INSERT INTO public.estimates (
  id, company_id, estimate_number, customer_party_id, title,
  status, approved_by, approved_at, created_by
) VALUES (
  '$ESTIMATE_ID', '$COMPANY_ID', 'T83-CONC',
  '$PARTY_ID', 'Concurrent conversion estimate',
  'approved', '$USER_ID', now(), '$USER_ID'
);

INSERT INTO public.estimate_items (
  id, company_id, estimate_id, item_number, description, unit, quantity, unit_rate
) VALUES (
  '$ITEM_ID', '$COMPANY_ID', '$ESTIMATE_ID',
  '1', 'Concurrent conversion BOQ item', 'item', 2, 125.50
);
SQL

echo "Starting session A and holding the estimate row lock after conversion..."
PGAPPNAME=phase83_conversion_holder psql "$DB_URL" -X -Atq -v ON_ERROR_STOP=1 >"$A_LOG" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '$USER_ID', true) IS NOT NULL;
SELECT public.convert_approved_estimate_to_invoice('$COMPANY_ID', '$ESTIMATE_ID');
SELECT pg_sleep(8);
COMMIT;
SQL
A_PID=$!

holder_ready=0
for _ in $(seq 1 80); do
  if [[ "$(psql "$DB_URL" -X -Atq -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'phase83_conversion_holder' AND wait_event = 'PgSleep'")" == "1" ]]; then
    holder_ready=1
    break
  fi
  sleep 0.1
done
if [[ "$holder_ready" != "1" ]]; then
  echo "FAIL: session A did not reach its post-conversion hold point."
  cat "$A_LOG"
  exit 1
fi

echo "Starting session B against the same approved estimate..."
PGAPPNAME=phase83_conversion_contender psql "$DB_URL" -X -Atq -v ON_ERROR_STOP=1 >"$B_LOG" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '$USER_ID', true) IS NOT NULL;
SELECT public.convert_approved_estimate_to_invoice('$COMPANY_ID', '$ESTIMATE_ID');
COMMIT;
SQL
B_PID=$!

contender_blocked=0
for _ in $(seq 1 60); do
  if [[ "$(psql "$DB_URL" -X -Atq -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'phase83_conversion_contender' AND wait_event_type = 'Lock'")" == "1" ]]; then
    contender_blocked=1
    break
  fi
  sleep 0.1
done

if [[ "$contender_blocked" != "1" ]]; then
  echo "FAIL: session B was not observed waiting for the estimate row lock."
  cat "$A_LOG" "$B_LOG"
  exit 1
fi

echo "Confirmed: session B is blocked until session A commits."
wait "$A_PID"
A_PID=""
wait "$B_PID"
B_PID=""

RESULT="$(psql "$DB_URL" -X -Atq -v ON_ERROR_STOP=1 -c "
SELECT
  (SELECT count(*) FROM public.sales_invoices
   WHERE company_id = '$COMPANY_ID' AND estimate_id = '$ESTIMATE_ID')
  || ':' ||
  (SELECT count(*) FROM public.sales_invoice_items li
   JOIN public.sales_invoices i ON i.id = li.invoice_id
   WHERE i.company_id = '$COMPANY_ID' AND i.estimate_id = '$ESTIMATE_ID')
  || ':' ||
  (SELECT count(DISTINCT li.source_estimate_item_id)
   FROM public.sales_invoice_items li
   JOIN public.sales_invoices i ON i.id = li.invoice_id
   WHERE i.company_id = '$COMPANY_ID' AND i.estimate_id = '$ESTIMATE_ID');
")"

if [[ "$RESULT" != "1:1:1" ]]; then
  echo "FAIL: expected one invoice, one copied line and one source link (1:1:1); received '$RESULT'."
  cat "$A_LOG" "$B_LOG"
  exit 1
fi

A_RESULT="$(grep -Eo '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' "$A_LOG" | head -n 1 || true)"
B_RESULT="$(grep -Eo '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' "$B_LOG" | head -n 1 || true)"
if [[ -z "$A_RESULT" || "$A_RESULT" != "$B_RESULT" ]]; then
  echo "FAIL: both sessions did not return the same invoice id."
  cat "$A_LOG" "$B_LOG"
  exit 1
fi

echo "PASS: two independent sessions converted the same approved estimate concurrently."
echo "PASS: PostgreSQL serialized the requests and both returned invoice $A_RESULT."
echo "PASS: exactly one draft invoice and one BOQ-linked invoice line were created."
