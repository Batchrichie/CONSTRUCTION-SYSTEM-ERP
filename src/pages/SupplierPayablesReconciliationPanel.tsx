import { useState } from "react";
import { RefreshCw, Scale } from "lucide-react";
import { useQuery } from "@tanstack/react-query";
import { useAuth } from "../contexts/AuthContext";

type ReconciliationRow = {
  as_of_date: string;
  currency_code: string;
  control_account_code: string;
  control_account_name: string;
  subledger_balance: number | string;
  gl_balance: number | string;
  difference: number | string;
  is_reconciled: boolean;
};

const today = () => new Date().toISOString().slice(0, 10);
const money = (value: number | string, currency: string) => new Intl.NumberFormat("en-GH", {
  style: "currency", currency, minimumFractionDigits: 2, maximumFractionDigits: 2,
}).format(Number(value ?? 0));

export default function SupplierPayablesReconciliationPanel() {
  const { client, company, permissions, roleCode } = useAuth();
  const canView = Boolean(
    permissions.includes("accounting.read")
    && permissions.includes("supplier_bills.read")
    && permissions.includes("supplier_payments.read")
    || ["owner", "admin", "accountant"].includes(roleCode ?? ""),
  );
  const [asOfDate, setAsOfDate] = useState(today);
  const reportQ = useQuery({
    queryKey: ["supplier-payables-gl-reconciliation", company?.id, asOfDate],
    enabled: Boolean(client && company && canView && asOfDate),
    queryFn: async () => {
      const { data, error } = await client!.rpc("supplier_payables_gl_reconciliation", {
        p_company_id: company!.id,
        p_as_of_date: asOfDate,
      });
      if (error) throw error;
      return Array.isArray(data) ? (data[0] as ReconciliationRow | undefined) ?? null : null;
    },
  });

  if (!canView) return <div className="form-alert error" role="alert">You need accounting, supplier bill and supplier payment read permissions to view this reconciliation.</div>;

  const report = reportQ.data;
  return (
    <section className="data-panel supplier-report-panel" aria-labelledby="supplier-payables-reconciliation-title">
      <div className="workspace-heading">
        <div>
          <p className="eyebrow">ACCOUNTS PAYABLE</p>
          <h2 id="supplier-payables-reconciliation-title">Payables reconciliation</h2>
          <p className="page-subtitle">Compare supplier bill and payment balances with Trade Payables in the General Ledger.</p>
        </div>
        <label>As at date
          <input aria-label="Reconciliation date" type="date" value={asOfDate} onChange={(event) => setAsOfDate(event.target.value)} />
        </label>
      </div>
      {reportQ.isLoading ? <p>Loading payables reconciliation…</p>
        : reportQ.error ? <div className="form-alert error" role="alert">{(reportQ.error as Error).message}</div>
        : !report ? <p className="empty-state">No reconciliation result is available for this date.</p>
        : <>
          <div className="stat-strip reconciliation-stat-strip">
            <div><span>Supplier subledger</span><strong>{money(report.subledger_balance, report.currency_code)}</strong></div>
            <div><span>General Ledger · {report.control_account_code}</span><strong>{money(report.gl_balance, report.currency_code)}</strong></div>
            <div><span>Difference</span><strong>{money(report.difference, report.currency_code)}</strong></div>
          </div>
          <div className="reconciliation-footer">
            <div>
              <span className={"status-pill " + (report.is_reconciled ? "status-issued" : "status-cancelled")}>
                {report.is_reconciled ? "Reconciled" : "Out of balance"}
              </span>
              <p>{report.control_account_name} · Account {report.control_account_code} · {report.as_of_date}</p>
            </div>
            <button type="button" className="outline-button" onClick={() => void reportQ.refetch()} disabled={reportQ.isFetching}>
              <RefreshCw size={15} /> {reportQ.isFetching ? "Refreshing…" : "Refresh"}
            </button>
          </div>
          <p className="page-subtitle">Supplier payments are counted once when posted. Bill allocations are settlement details and do not create additional General Ledger entries.</p>
        </>}
    </section>
  );
}
