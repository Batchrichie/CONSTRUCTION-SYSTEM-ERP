# Construction System ERP — Delivery Roadmap

Last updated: 2026-12-27  
Baseline: `main` includes Phase 9.6 (PR #91; merge `72bf62f167abe70720a69251eee9797e888c24ab`) and navigation workflow reorganisation (PR #93; merge `ba3deb8b139eb7a1b334e5d3d0cebcc16229a915`); supplier statements, payable ageing and AP-to-GL reconciliation are complete

This is the working delivery plan. Work through one phase at a time, in order. A phase is complete only when its acceptance criteria are implemented, automated checks pass, the reviewed PR is merged, and any required manual release checks are explicitly recorded.

## Working rules

- Inspect the current code and tests before changing anything; do not rebuild working features.
- Prefer regression tests and isolated CI/local databases before production changes.
- Database changes require versioned migrations. Never apply a migration to the live Supabase project without explicit approval.
- Never weaken RLS, grants, permission checks, accounting invariants, or audit history to make tests pass.
- Verify the exact PR head and all relevant GitHub Actions jobs before merging.
- Keep this roadmap and the detailed [Phase 7 verification plan](phase-7/verification-plan.md) updated as work is completed.
- For external/manual checks (email delivery, Auth dashboard settings, backups), record evidence and owner; do not mark complete based on assumptions.

## Product-wide page and navigation standards — MANDATORY

This section is the product's page-design and information-architecture baseline. Every new page, tab, form or workflow must follow it. Do not add a page as an isolated feature or invent a new visual pattern for each phase. When a requirement conflicts with an existing page, improve the shared standard and update the affected pages consistently rather than creating a one-off exception.

### Canonical navigation order

Keep the sidebar sections and page order below stable. The order is by business workflow, not alphabetically. Any new page must be assigned to the appropriate section and placed beside its workflow dependencies.

1. **Workspace:** Overview; Projects.
2. **Commercial:** Customers & Suppliers; Estimates & BOQ; Sales & Invoicing.
3. **Finance:** Accounting; Expense Allocation; Supplier Statements & Ageing; Reports. Add finance pages beside the relevant accounting workflow (for example, supplier bills/payments and reconciliations remain in Finance).
4. **Operations:** Cost Codes & Centres; Project Budgets; Budget vs Actual; Procurement; Site Operations.
5. **Administration:** People; Settings.

The route registry is the source of truth for navigation labels, section membership, icons and ordering. Keep breadcrumb section/page labels in sync with the active route. Do not duplicate a route or create a second menu entry for the same page. The Customers & Suppliers route is a Commercial page and must remain immediately before Estimates & BOQ.

### Standard page anatomy

Every standard workspace page should use the established Customers & Suppliers page as the reference implementation and follow this consistent hierarchy:

1. **Page heading:** clear page title, concise purpose/description and primary action in the same predictable location.
2. **Summary area:** only relevant KPIs/status totals; use consistent card sizing, typography, spacing and responsive wrapping.
3. **Toolbar:** search, filters, date range, status controls and refresh/export actions in a consistent row that wraps cleanly on smaller screens.
4. **Main content:** consistent table/list treatment with aligned headers, readable amounts/dates, empty/loading/error states, pagination where needed and clear row actions.
5. **Record detail:** use a consistent detail view/drawer/modal pattern with source references, status, audit/history and related records.
6. **Responsive behavior:** desktop, tablet and mobile layouts must remain usable; no clipped tables, overlapping controls or horizontal page overflow. Tables may have their own intentional horizontal scroll container.

### Standard forms and dialogs

- Use responsive popup/modal forms for create/edit workflows; do not introduce inline forms where the established pattern is a modal.
- Match Customers & Suppliers form conventions: clear title and context, grouped fields, consistent labels/help text, required-field indicators, validation messages, footer actions and cancel/close behavior.
- Keep forms readable at mobile widths; use a sensible one- or two-column field grid that collapses to one column on narrow screens.
- Preserve entered values when validation fails. Disable duplicate submissions while saving and show success/error feedback.
- Separate draft capture, approval, posting, allocation and cancellation actions. Never imply that saving a draft posts an accounting transaction.
- Confirm destructive or irreversible actions and explain their effect before execution.

### Workflow and accounting consistency

- Connect pages in the order users perform the work. Examples: customer/supplier master → estimate/BOQ → invoice/bill → receipt/payment → allocation → statement/ageing → subledger-to-GL reconciliation → reporting; cost codes/centres → project budget → actual cost allocation → budget-vs-actual.
- Show relevant source-document links and drill-downs rather than duplicating data-entry or posting logic on multiple pages.
- Keep terminology, status labels, date/currency formatting, empty states and action wording consistent across modules.
- Reuse shared components and existing service/RPC layers. A page must not implement a second version of an accounting posting or balance calculation.
- Respect the existing company scoping, RLS, permissions, audit history, open-period, idempotency and balanced-journal controls on every surface.

### Mandatory page acceptance checklist

A page or substantial page revision is not complete until all applicable checks pass:

- [ ] Correct section and position in canonical navigation; breadcrumb and active state work.
- [ ] Page heading, primary action, summary, toolbar and content follow the standard anatomy.
- [ ] Tables, filters, empty/loading/error states and responsive behavior are consistent.
- [ ] Create/edit forms use the standard responsive popup pattern and consistent validation.
- [ ] Detail view exposes status, history and related source records where relevant.
- [ ] Permissions and company isolation are enforced in UI and server/database layers.
- [ ] Accounting actions clearly distinguish draft, approval, posting, allocation and reversal.
- [ ] Automated tests cover route/navigation behavior, primary user flows and key validation/permission cases.
- [ ] Existing pages affected by shared changes are regression-tested.
- [ ] Roadmap and relevant documentation are updated in the same delivery PR.

### Page-delivery rule for all future phases

Before implementing a phase, list every page/tab/form that will be added or materially changed and map it to the canonical navigation and page anatomy above. Include UI/page work in the phase scope and acceptance criteria—not as an untracked follow-up. Review the resulting pages together as one coherent module before merging. Do not start the next feature phase while a newly added page is visibly inconsistent with the shared standard.

---

## Part A — Phase 7: integration verification and hardening

Phase 7 is the release gate proving the foundations work together under authenticated use. It is not a feature-count milestone.

### 7.1 Authentication and company workspace — COMPLETE (user-confirmed)

1. Deterministic initial sign-in rendering when Supabase configuration is missing — complete.
2. Distinguish missing membership from failed membership/company lookup — complete.
3. Retry transient workspace lookup failures — complete.
4. Ignore stale lookup responses after sign-out or a newer request — complete.
5. Verify email confirmation and password recovery with a real development user — complete (user confirmed signup/email flow and password-reset email delivery using the development account; redirect destination was the deployed Vercel app).
6. Verify first-company onboarding with authenticated tests — complete (PR #41).
7. Verify duplicate-company protection with authenticated tests — complete (PR #41; duplicate requests leave no extra company, membership or profile).
8. Verify role changes and suspended membership behaviour — complete (PR #42; owners can change ordinary member roles, and suspension immediately revokes workspace access).

The user confirmed this real-user check complete in November 2026. Do not reopen it unless a new authentication defect is reported.

### 7.2 Accounting controls — COMPLETE (PRs #44–#52)

1. Chart-of-account seed integrity and account activation/deactivation rules — complete (PR #44; 10 pgTAP assertions cover seeded flags, inactive/non-postable/manual-restricted accounts, posting-time revalidation and viewer permissions).
2. Fiscal-year and period creation, opening, closing and locking — complete (PR #35 and PR #46; 20 lifecycle assertions cover creation, authorization, valid/invalid transitions, overlap/containment, draft-journal and empty/open-period close guards, locked-period posting, audit trail and direct-write restrictions).
3. Balanced journal draft creation; reject unbalanced and invalid lines — complete (PR #48; six additional pgTAP assertions cover minimum line count, zero/negative amounts, malformed/unavailable accounts and no partial header; existing coverage verifies balanced totals and unbalanced lines).
4. Atomic posting, idempotency and duplicate submission handling — complete (PR #33 and verified in PR #48 CI: audit-write failure rolls back the complete posting transaction; repeated post returns the existing number; concurrent same-key draft requests return one draft; concurrent posting returns one number and creates exactly one posting, ledger pair, audit record and counter increment).
5. Closed-period posting rejection with no journal, ledger, number-counter or audit side effects — complete (PR #51; five pgTAP assertions).
6. Reversal linkage, opposite debit/credit lines, preservation of the original posted journal, duplicate-reversal rejection and atomic failure — complete (PR #36 and existing regression coverage).
7. Trial-balance reconciliation after the actual reversal RPC — complete (PR #52; four additional pgTAP assertions verify zero cash/bank closing balances, debit-credit equality and account-by-account reconciliation to the general ledger).

All seven accounting-control steps are complete. PR #52's exact head passed frontend CI, isolated Supabase migration startup, the full pgTAP suite and all three concurrency suites; the Vercel preview was Ready. The database job log confirmed `journal_posting_integrity.test.sql` and the full pgTAP run passed. No live Supabase migration was applied.

### 7.3 Project cost controls — COMPLETE

The user-defined seven-step workstream is complete and merged in PR #38 (merge commit `94246238dae0595d901bde2252c58d2d15bbddfd`).

1. Project/contract/customer links and company boundaries.
2. Budget setup and cost-code validity.
3. Split project/overhead allocations reconcile to the source expense debit.
4. Incomplete and over-allocated expense lines are rejected atomically.
5. Project cost reports reconcile to attributed posted journal lines.
6. Project cost ledger reconciles to posted expenses.
7. Reversals return project and overhead cost ledgers to net zero.

PR #38 includes the overhead ledger correction migration and regression tests. CI applied migrations only to its isolated test database; the live development database was not migrated by that PR.

### 7.4 Commercial workflows — IN PROGRESS

1. Customer/supplier creation and contact access under role permissions — audit and verify.
2. Estimate/BOQ calculations agree with PostgreSQL totals — covered by merged estimate/BOQ verification work; retain regression coverage.
3. Invalid customer, project and contract links are rejected — covered by prior validation work; verify coverage remains in main.
4. Submit/approve/reject/cancel permissions and immutable status history — workflow/status-history work and concurrency coverage exist; verify full acceptance criteria.
5. Revision cloning preserves source estimate and BOQ sections/items without duplication or loss — pending final verification.
6. Concurrent revision creation cannot generate duplicate revision numbers — pending final verification.

### 7.5 Security, quality and production readiness — REVIEWED WITH EXPLICIT DEFERRALS

1. Cross-company isolation and role-specific access using at least two authenticated users — accounting membership isolation regression coverage exists (PR #37); broaden to all relevant data surfaces and roles.
2. Review grants, RLS policies, SECURITY DEFINER functions and exposed views.
3. Enable Supabase Auth leaked-password protection — dashboard action pending; do not change without explicit authorization.
4. Add deterministic database tests and authenticated browser integration tests.
5. Keep CI green and document exact checks and evidence.
6. Define backup, recovery, monitoring and deployment procedures before production use.
7. Run realistic end-to-end sample workflows and complete a production-readiness review.

### Phase 7 exit gate

The roadmap was not updated as the user-directed work progressed. The user explicitly authorized transition into Phase 8 after the Phase 7 work and merges. Phase 7.1's real-user email/password-recovery check is user-confirmed complete; Phase 7.2 and 7.3 are complete. The user explicitly deferred authenticated browser tests (PR #64 was closed unmerged) and asked to skip the leaked-password protection dashboard item. PR #65 merged the backup/recovery runbook. Treat those two user-directed deferrals as recorded exceptions, not as permission to silently re-open Phase 7 or block the current Phase 8 work. Continue to preserve all security controls and keep production readiness work visible for later review.

## Part B — Product delivery after Phase 7

These are the planned feature phases. Their detailed scope and acceptance criteria will be refined before each phase begins.

### Phase 8 — Sales, invoicing and accounts receivable — IN PROGRESS

Follow these implementation slices in order. Each slice requires scoped acceptance criteria, automated tests, passing CI and a reviewed merge before the next slice begins.

1. **8.1 Customer invoice draft data foundation — COMPLETE (PR #66; merge `bb85e658285b433a945fe4cf2aff664c21712d7f`).** Company-scoped invoice header, line items, automatic INV numbering, four-decimal line calculations, draft-only access controls, status history and pgTAP coverage. Drafts do not post to the ledger or recognise revenue.
2. **8.2 Customer invoice workspace — COMPLETE (PR #67; merge `8700c221c13d1d09e88d19cd2f6c2baa1849c488`).** Invoice register/search, draft entry, customer/project selection, line entry, totals and detail view. Frontend tests, database regression/concurrency checks and Vercel preview passed.
3. **8.3 Quotation/approved-estimate to invoice workflow — COMPLETE (PR #69; merge `e137087df32938e4182dd71f2dfb8d1ce6be1000`).** Reused the approved Estimates/BOQ workflow as the quotation source; no duplicate sales-order module was added. A permission-checked atomic RPC converts an approved estimate into one company-scoped draft invoice, carries customer/project/contract/currency/discount/tax/scope details, copies all BOQ lines with source-item traceability, and serializes repeat/concurrent requests so they return the same invoice. The Estimates screen exposes the conversion action to authorised users and opens the resulting draft in Sales Invoices. Draft conversion remains non-posting: it creates no receivable, revenue or journal entry. pgTAP covers eligibility, permissions, copied lines/totals, source preservation and non-posting; the two-session conversion concurrency test passed. Full database regression/concurrency checks, frontend type/build/tests/lint and Vercel preview passed.
4. **8.4 Invoice issue and cancellation lifecycle — COMPLETE (PR #71; merge `49d0f7ec7b39324e0ab0989d7fb1d6fb5a7de5d2`).** Company-permission checked issue/cancel RPCs, row locking, idempotent posting and reversal through the existing journal engine. Issue debits Trade Receivables and credits Contract Liabilities without recognising revenue; cancellation reverses the journal and preserves history. Tax-bearing and foreign-currency invoices remain blocked pending supported configuration. Frontend actions, pgTAP regression coverage and two-session issue concurrency test passed with full CI and Vercel preview. No live database migration was applied.
5. **8.5 Customer receipts and allocations — IN PROGRESS.** Record cash/bank/MoMo receipts, allocate partially or fully to invoices, handle unallocated receipts and overpayments, and reconcile receipt postings to the general ledger. Do not permit duplicate allocation or over-allocation. Step 1 (receipt database foundation) is COMPLETE (PR #72; merge `8070239eda46fe74a6a66f2a4a155de8bbbcbab6`): company-scoped receipt headers, RCT numbering, Cash/Bank/MoMo account validation, active-customer and base-currency checks, draft-only writes, RLS/permissions and immutable status history. Step 2 (controlled receipt posting) is COMPLETE (PR #73; merge `10fab87915e5086a50a1317630af12d7c12d1011`): debit the selected Cash/Bank/MoMo asset account, credit Trade Receivables, enforce accountant and accounting-post permissions, validate customer/account/open period, post through the existing journal engine, and retain source linkage, idempotency and immutable history. Frontend CI, isolated migration/pgTAP regression tests, all seven concurrency tests and Vercel preview passed; no live Supabase migration was applied. Step 3 (customer receipt allocation to issued invoices) is COMPLETE (PR #74; merge `87b6771dbb71b55e64df852d218c9229b3cdd26b`): immutable, idempotent subledger allocations; partial/full payments; multiple receipts per invoice and one receipt across invoices; unapplied overpayments; invoice/receipt balance views; row-lock protection against concurrent over-allocation; and cancellation guard for invoices with allocations. The pgTAP suite (28 files / 431 assertions), frontend CI, isolated migration and all concurrency checks passed, including the two-session receipt allocation race (only one GHS 80 allocation was accepted against a GHS 100 invoice; the competing request was rejected and GHS 20 remained outstanding). The Vercel preview check passed. Allocation creates no second journal entry and does not recognise revenue. No live Supabase migration was applied.
6. **8.6 Credit notes and adjustments — IN PROGRESS.** Link credit notes to original invoices, validate amounts and reasons, enforce period and permission controls, and post reversals/adjustments atomically without rewriting original invoices. Step 1 (credit-note draft database foundation) is COMPLETE (PR #75; merge `3832c9db0708491929e4ba5c75a4752081dede08`): company-scoped credit-note headers, lines and status history; automatic CN numbering; source invoice/customer/currency validation; draft-only line editing; RLS and role permissions; totals view; and pgTAP regression coverage. The initial numbering assertion was corrected to the existing `CN-0001` format. Frontend CI (type-check/build, tests and lint), isolated Supabase migration/pgTAP and concurrency workflow, and Vercel preview all passed on the exact final PR head. No live Supabase migration was applied. Step 2 (controlled credit-note issue) is COMPLETE (PR #76; merge `6c4cdc85fbc450b3b3f6cea2de27299db7dd4890`): accountant/accounting-post permission checks, source-invoice locking and over-credit protection, positive priced-line/discount validation, base-currency and no-tax guardrails, open-period validation, atomic debit to Contract Liabilities / credit to Trade Receivables, idempotent journal linkage, immutable status history and audit event. It blocks invoice cancellation while active credit notes exist and prevents generic journal reversal bypass. Frontend CI, isolated migration/pgTAP, all concurrency tests and Vercel preview passed on exact head; no live Supabase migration was applied. Step 3 (credit-note application and receivables reconciliation) is COMPLETE (PR #77; merge `d00488b067043ffd3676c5139567a0cc0ed89a03`): immutable company-scoped application records; partial credit applications to the original invoice; idempotency and row-lock protection against duplicate/over-application; invoice, credit-note and customer net-receivable balance views; unapplied credits treated as customer credits; audit history and permission controls. Applications are subledger-only and create no second journal entry. The 17-assertion pgTAP test, isolated migration/regression suite, all concurrency tests including the two-session credit-note application race, frontend CI/typecheck/build/tests/lint and Vercel preview passed on the exact PR head. No live Supabase migration was applied.
7. **Sales & Invoicing UI integration — COMPLETE (PRs #79, #81, #82 and #83).** Accountants can use the Phase 8.5/8.6 backend through the workspace: invoice register and lifecycle, receipt/credit allocation detail, invoice settlement summaries, receipt and credit-note history, and date-filtered customer statements with opening/closing balances. PR #81 completed responsive popup forms; PR #82 added invoice history and customer statements; PR #83 aligned the Sales & Invoicing register and forms with the Customers & Suppliers page. The UI reuses existing RPCs and immutable balance/allocation views; it adds no duplicate posting logic. All PR checks passed. No production database changes were made for these UI slices.
8. **8.7 Receivables ageing, customer statements and reconciliation — IN PROGRESS.** Step 1 (as-at-date receivables ageing foundation) is COMPLETE (PR #80; merge `0be18eb6d5e97007d0e992f1dc85ab83d6c5ad36`): permission-checked, SECURITY INVOKER invoice-level ageing with not-due, 1–30, 31–60, 61–90 and over-90-day buckets, historical receipt/credit cut-off logic, and pgTAP coverage. Step 2 (customer statements with invoice, receipt and credit-note drill-down) is COMPLETE (PR #82; merge `3946396fd55c379916049bf33942e14d491d6336`): opening balance, dated transactions, running balance, closing balance and print support. Step 3 (AR subledger-to-GL reconciliation) is COMPLETE (PR #84; merge `279efd5340da106941c17e3243ae65057e17f138`): a read-only, permission-checked as-at-date report compares posted invoice, receipt and credit-note source balances with account 1140 (Trade Receivables), and the Sales Invoices workspace displays subledger, GL and variance totals with a reconciliation status. Automated pgTAP and frontend tests passed. No production migration has been applied.
9. **8.8 Sales reporting and release checks — COMPLETE (PR #85; merge `470adb7e9772beb1f3fd9b63c6112f1bd855298e`).** A read-only customer activity RPC reports billed invoices net of dated cancellations, posted receipts, issued credit notes and period-end customer receivables reconstructed from posted invoices, receipts and credits to align with the AR control balance, separated by currency. The Sales & Invoicing workspace includes a Sales Reports tab with date filters, per-currency summaries and customer open-invoice/project drill-down. The PR added pgTAP and frontend coverage; the exact merged head passed its required checks. No production migration was applied.

**Accounting boundaries:** invoice draft creation is non-posting; invoice issue, receipt, allocation and construction revenue recognition are distinct events. Apply the existing accrual accounting, company isolation, RLS, permission, open-period, balanced-journal, idempotency and audit-history rules. No live Supabase migration or dashboard change without explicit user approval.

### Phase 9 — Purchases and accounts payable — IN PROGRESS

1. **9.1 Supplier bill draft database foundation — COMPLETE (PR #86; merge `0a66d679a8e4731cc30177e1b770af8ceffd5e70`).** Company-scoped supplier bill headers and priced lines, automatic BILL numbering, case-insensitive supplier invoice-reference duplicate protection, account/project/cost-code/cost-centre classification, totals, immutable status history, RLS and role permissions. Draft capture is non-posting. Isolated pgTAP and frontend CI passed on the exact PR head. No live Supabase migration was applied.
2. **9.2 Supplier bill approval and posting — COMPLETE (PR #87; merge `7e2b2605998770aba91889feed28c3bf14e94ff1`).** Adds accountant approval permission and one atomic approval/posting RPC with row locking, supplier and bill-line revalidation, open-period and base-currency checks, explicit tax/discount guardrails, idempotent journal creation, debit postings to each classified expense/asset account and credit to Trade Payables (2110), linked journal metadata, immutable draft → approved → posted history and an audit event. The Estimates & BOQ totals view also exposes its header dates. Frontend CI and isolated migration/pgTAP checks passed. No live Supabase migration has been applied.
3. **9.3 Supplier payment recording and posting — COMPLETE (PR #88; merge `ad850bbb10c07cb5207b3052dbf0d9ba20f57574`).** Company-scoped Cash/Bank/MoMo payment drafts with generated SPY references, active-supplier/base-currency/account-subtype validation, strict four-decimal precision, draft-only editing, RLS and role permissions. Accountant-only atomic posting debits Trade Payables (2110) and credits the selected cash/bank/mobile-money asset account. Includes open-period validation, row locking, idempotency hash, posted-journal linkage, immutable status history and an audit event. Payment-to-bill allocation remains separate for Phase 9.4. The 28-assertion pgTAP suite, frontend CI, isolated migration tests and all existing two-session concurrency/idempotency workflows passed on the PR head. No live Supabase migration has been applied.
4. **9.4 Payment allocation — COMPLETE (PR #89; merge `fc2589efd0328501dcc1e77eb7f284144332fcf9`).** Immutable company-scoped allocations connect posted supplier payments to posted supplier bills. Supports partial/full settlement, multiple payments per bill, one payment across multiple bills, unapplied supplier credits, same-supplier/currency validation, four-decimal amounts, idempotent retries, row-lock protection against over-allocation, audit history and read-only payment/bill balance views. Allocation is subledger-only and creates no second GL journal. pgTAP and a two-session bill over-allocation race test passed, along with frontend CI and all existing database concurrency workflows on the exact final PR head. No live Supabase migration has been applied.
5. **9.5 Supplier statements and payable ageing — COMPLETE (PR #90; merge `7f9f02ec54f6e90f4f524facbaf440e0695660ad`).** Added read-only historical payable ageing with five ageing bands, supplier statements with opening/closing and running balances, bill/payment activity, unapplied supplier credits and supplier/currency filters. Frontend CI, isolated Supabase migration/pgTAP and concurrency workflows passed. No live Supabase migration was applied.
6. **9.6 Accounts Payable-to-General Ledger reconciliation — COMPLETE (PR #91; merge `72bf62f167abe70720a69251eee9797e888c24ab`).** Added read-only historical AP subledger-to-GL comparison against Trade Payables (2110), permission checks, variance/reconciled status and Supplier Statements & Ageing workspace integration. Frontend CI, database regression and concurrency checks passed. The migration was subsequently reviewed and deployed to the live Supabase project with explicit user approval; post-deployment checks confirmed the AP and AR reconciliation RPCs and required supplier tables/RLS.

### Phase 10 — Procurement and approvals — IN PROGRESS

1. **10.1 Purchase requisitions — IN PROGRESS.** Deliver the Procurement workspace in Operations using the Customers & Suppliers page anatomy and responsive popup form standard. Scope includes a company-scoped requisition register and detail/history view; project-linked request header; item/service lines with quantity, unit, estimated cost and optional active cost code; atomic draft save/edit; generated PRQ references; draft → submitted → approved/rejected lifecycle; requester/approver separation for approval; required rejection reasons; permission checks, RLS, audit log and immutable status history. Saving/submitting/approving a requisition is not a purchase order and must not create a supplier bill, inventory movement, payable or GL journal. Page impact: replace the Procurement placeholder route with the Purchase Requisitions workspace; add responsive create/edit and rejection popup forms; keep Procurement in its existing Operations position. Acceptance requires pgTAP regression coverage for company isolation, roles, precision, draft-only line writes, submission validation, approval/rejection and history; frontend tests for register, details and modal flows; full CI and Vercel preview on the exact PR head. No live migration without explicit approval.
2. **10.2 Approval limits and delegated authority — IN PROGRESS.** Step 1 (database foundation) is COMPLETE (PR #95): company-scoped effective-dated role/amount approval rules, time-bounded delegations and requisition approval-step records, protected by RLS and dedicated configuration/delegation permissions. **10.2.2 — approval policy and delegation management — COMPLETE (PR #96; merge `14bc2b6ad78643ad7f4c6667d76c36091edcdc85`).** Added private permission-checked RPCs to create/deactivate effective-dated GHS approval rules and create/revoke time-bounded delegations; validates approver-role capability, prevents overlapping amount bands and delegator windows, requires active company memberships and writes audit events. Replaced the Administration → Settings placeholder with the approval rules/delegations workspace using standard page anatomy and responsive modal forms. The migration was reviewed and applied to live Supabase; all four private functions and public RPCs were verified, both configuration tables retain RLS and anonymous execution is denied. **10.2.3 — sequential approval routing and delegated approvals — IN PROGRESS.** Snapshot matching amount/effective-date rules into consecutive approval steps when a requisition is submitted; fail closed when an active policy has a missing level or no matching amount band; allow only the current pending level to be decided; enforce current role membership or an active, non-revoked delegation from a member holding that exact approver role; prevent requester/submitter self-approval; make same-step retries idempotent; stop on rejection and mark later steps skipped; retain append-only decision/delegation events. Keep the legacy owner/admin approval path only for requisitions submitted before an effective policy is configured. Page impact: Procurement route only; add approval-chain status and delegated decision trace to the existing Purchase Requisitions detail view; no duplicate page or navigation change. **10.2.4 — regression, concurrency and release verification — IN PROGRESS.** Add a dedicated two-session local-database race test proving that concurrent same-actor/same-decision retries serialize behind the requisition/step locks and create exactly one immutable decision-history event. Run the full pgTAP suite, all existing concurrency suites and frontend CI on the exact PR head; review policy-gap, delegation, self-approval, role revocation, company isolation and legacy-fallback coverage. Production migration remains separate and requires explicit approval.
3. **10.3 Supplier RFQs and quotation comparison — PLANNED.** Invite suppliers, capture comparable line pricing/lead times/terms, evaluate and record the selected quotation with supporting history.
4. **10.4 Purchase orders — PLANNED.** Convert an approved requisition/selected quotation into a controlled supplier purchase order with revisions, commitments and supplier communication.
5. **10.5 Goods/service receipt — PLANNED.** Record partial/full receipt, inspection/acceptance and project/cost-code attribution; link accepted quantities to supplier bill matching without duplicating AP or GL posting.

**Phase 10 accounting boundary:** an approved requisition is an internal authorisation only. It is not a supplier commitment, stock receipt, expense recognition, payable or journal entry. Budget commitment tracking will be introduced with the later purchase-order workflow.

### Phase 11 — Inventory and warehouse management
- Items, units of measure, warehouses and stock locations.
- Receipts, issues, transfers, adjustments and stock counts.
- Valuation, inventory-to-GL reconciliation and project material issues/returns.

### Phase 12 — Construction site operations
- Site diaries, daily reports, labour, equipment and subcontractor records.
- Material usage, progress quantities, site instructions and evidence attachments.
- Project/site permissions and operational dashboards.

### Phase 13 — Construction financial management
- Work in progress and cost-to-complete.
- Progress claims/certificates, advances, retention and variations.
- Contract assets/liabilities and construction revenue recognition based on contract facts and applicable accounting policy.
- Project margin, forecast and earned-value reporting.

### Phase 14 — Ghana tax and payroll
- Effective-dated Ghana tax configuration and statutory calculations.
- PAYE, SSNIT Tier 1, Tier 2/QLAC and configured Tier 3 contributions.
- Payroll, payslips, statutory reports and accounting postings.
- Validate requirements against current Ghana law before release.

### Phase 15 — Architecture, engineering and real estate
- Design stages, deliverables, drawing/document revisions and approvals.
- Professional time/cost tracking and client deliverables.
- Properties, units, sales, leases, deposits and property-related accounting.

### Phase 16 — Management reporting and analytics
- Management dashboards and configurable reports.
- Project profitability, cash flow, budgets, commitments and forecasts.
- Consolidated operational reporting with drill-down to source transactions.

### Phase 17 — Production release
- Performance, security and accessibility review.
- Backup/restore rehearsal, monitoring, incident response and deployment runbooks.
- Data migration and opening-balance procedures.
- User acceptance testing, training material and final release approval.

## Standard workflow for every phase

1. Inspect existing implementation, schema, permissions and tests.
2. Write scoped acceptance criteria and identify dependencies.
3. Implement the smallest coherent change on a feature branch.
4. Add/update automated tests, including database and concurrency tests where relevant.
5. Run CI and inspect underlying job/step results and logs.
6. Fix failures and review the final diff for security/accounting regressions.
7. Merge only when required checks pass.
8. Update this roadmap and phase-specific documentation with evidence.
9. Keep production migrations and dashboard changes separate; obtain approval before applying them.
