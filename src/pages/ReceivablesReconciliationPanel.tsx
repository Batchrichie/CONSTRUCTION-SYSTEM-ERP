import { useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { RefreshCw } from "lucide-react";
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

function formatMoney(value: number | string, currency: string) {
  return new Intl.NumberFormat("en-GH", {
    style: "currency",
    currency,
    minimumFractionDigits: 2,
    maximumFractionDigits: 2,
  }).format(Number(value ?? 0));
}

export default function ReceivablesReconciliationPanel() {
  const { client, company, permissions, roleCode } = useAuth();
  const canView = Boolean(
    permissions?.includes("accounting.read")
    || ["owner", "admin", "accountant"].includes(roleCode ?? ""),
  );
  const [asOfDate, setAsOfDate] = useState(() => new Date().toISOString().slice(0, 10));

  const reportQ = useQuery({
    queryKey: ["sales-receivables-gl-reconciliation", company?.id, asOfDate],
    enabled: Boolean(client && company && canView && asOfDate),
    queryFn: async () => {
      const { data, error } = await client!.rpc("sales_receivables_gl_reconciliation", {
        p_company_id: company!.id,
        p_as_of_date: asOfDate,
      });
      if (error) throw error;
      return Array.isArray(data) ? (data[0] as ReconciliationRow | undefined) ?? null : null;
    },
  });

  if (!canView) return null;

  const report = reportQ.data;
  return (
    <section className="data-panel receivables-reconciliation-panel" aria-labelledby="receivables-reconciliation-title">
      <div className="workspace-heading">
        <div>
          <p className="eyebrow">SALES / RECEIVABLES</p>
          <h2 id="receivables-reconciliation-title">Receivables reconciliation</h2>
          <p className="page-subtitle">Compare customer balances with the Trade Receivables control account in the General Ledger.</p>
        </div>
        <label className="reconciliation-date">As at
          <input aria-label="Reconciliation date" type="date" value={asOfDate} onChange={(event) => setAsOfDate(event.target.value)} />
        </label>
      </div>

      {reportQ.isLoading ? <p>Loading receivables reconciliation…</p>
        : reportQ.error ? <div className="form-alert error" role="alert">{(reportQ.error as Error).message}</div>
        : !report ? <p className="empty-state">No reconciliation result is available for this date.</p>
        : <>
          <div className="stat-strip reconciliation-stat-strip">
            <div><span>Customer subledger</span><strong>{formatMoney(report.subledger_balance, report.currency_code)}</strong></div>
            <div><span>General Ledger · {report.control_account_code}</span><strong>{formatMoney(report.gl_balance, report.currency_code)}</strong></div>
            <div><span>Difference</span><strong>{formatMoney(report.difference, report.currency_code)}</strong></div>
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
        </>}
    </section>
  );
}
