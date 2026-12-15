# Phase 8.8 — Sales reporting and release checks

## Objective

Give the accounting team a reliable, date-filtered view of customer billing and collections, with drill-down to source invoices, receipts and credit notes. Reuse the existing sales subledgers and reporting functions; do not introduce a second posting path.

## Accounting boundaries

- Report **billed sales**, not recognised construction revenue. Invoice issue currently posts Trade Receivables against Contract Liabilities; revenue recognition remains a separate construction-finance workflow.
- Receipts are reported from posted receipts. Receipt allocations only settle invoice balances and must not create a second journal entry.
- Credit notes are reported from issued credit notes. Applying a credit note is a subledger-only action and must not create another journal entry.
- Show amounts by currency; do not aggregate different currencies into one total.
- All report queries must be company-scoped and permission checked. Preserve RLS, SECURITY INVOKER, least-privilege grants and historical cut-off behaviour.
- Do not hard-code Ghana tax rates. Tax-bearing sales remain unavailable until effective-dated tax configuration is implemented and verified.

## Delivery slices

1. **Sales reporting foundation**
   - Inspect current invoice, receipt, credit-note, ageing and reconciliation views/RPCs.
   - Define report measures and historical date semantics.
   - Add a read-only, permission-checked reporting query only where existing sources cannot safely provide the required result.
   - Add pgTAP coverage for date cut-offs, status handling, company isolation, currency separation and permissions.
2. **Sales reporting workspace**
   - Add a Sales Reports view reachable from the Sales & Invoicing workspace.
   - Provide date-range filters and clearly labelled billed, collected, credited and outstanding measures.
   - Provide customer/project drill-down to source transactions.
   - Link to existing customer statements, receivables ageing and AR-to-GL reconciliation.
   - Keep the layout responsive and consistent with the existing workspace.
3. **Release regression**
   - Cover invoice draft → issue → receipt posting → allocation → credit-note issue → application.
   - Confirm reporting totals reconcile to existing invoice/receipt/credit-note subledgers and account 1140 where applicable.
   - Run frontend tests, isolated Supabase migration/pgTAP tests, concurrency suites and Vercel preview checks.
   - Record any manual release checks and tax-configuration limitations.

## Acceptance criteria

- Report totals are reproducible for a selected reporting period and do not include draft documents.
- Receipts and credit notes are counted using their effective posting dates; allocations do not double-count cash or credits.
- Outstanding receivables agree with the existing invoice/customer balance sources for the same cut-off.
- Different currencies remain separate.
- Users without the required company permissions cannot retrieve the report.
- No cross-company data is exposed.
- No duplicate journal entries or revenue recognition are introduced.
- Automated checks pass on the exact PR head before merge.
- No live Supabase migration or dashboard change is made without explicit user approval.

## Current status

Planning baseline: main at merge commit 279efd5340da106941c17e3243ae65057e17f138 (Phase 8.7 complete). Step 1 is implemented on the current feature branch. The report RPC uses posted journal dates for invoices, receipts, credit notes and cancellations, and reuses the period-end receivables ageing function. The Sales Reports workspace provides date filters, currency-separated customer summaries and an open-invoice drill-down with linked project labels. Database and frontend tests have been added; final CI review and additional regression hardening remain pending.
