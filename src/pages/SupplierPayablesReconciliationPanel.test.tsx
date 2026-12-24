import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { beforeEach, describe, expect, it, vi } from "vitest";
import SupplierPayablesReconciliationPanel from "./SupplierPayablesReconciliationPanel";

const mocks = vi.hoisted(() => ({ rpc: vi.fn() }));
vi.mock("../contexts/AuthContext", () => ({
  useAuth: () => ({
    client: { rpc: mocks.rpc },
    company: { id: "company-1", base_currency: "GHS" },
    permissions: ["accounting.read", "supplier_bills.read", "supplier_payments.read"],
    roleCode: "accountant",
  }),
}));

function renderPanel() {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return render(<QueryClientProvider client={queryClient}><SupplierPayablesReconciliationPanel /></QueryClientProvider>);
}

describe("supplier payables reconciliation panel", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.rpc.mockResolvedValue({
      data: [{
        as_of_date: "2026-12-15",
        currency_code: "GHS",
        control_account_code: "2110",
        control_account_name: "Trade Payables",
        subledger_balance: 125,
        gl_balance: 125,
        difference: 0,
        is_reconciled: true,
      }],
      error: null,
    });
  });

  it("shows matching supplier subledger and general ledger balances", async () => {
    renderPanel();
    expect(await screen.findByText("Reconciled")).toBeInTheDocument();
    expect(screen.getByText("Supplier subledger")).toBeInTheDocument();
    expect(screen.getByText("General Ledger · 2110")).toBeInTheDocument();
    await waitFor(() => expect(mocks.rpc).toHaveBeenCalledWith(
      "supplier_payables_gl_reconciliation",
      expect.objectContaining({ p_company_id: "company-1" }),
    ));
  });

  it("reruns the report when the reporting date changes", async () => {
    renderPanel();
    await screen.findByText("Reconciled");
    fireEvent.change(screen.getByLabelText("Reconciliation date"), { target: { value: "2026-11-30" } });
    await waitFor(() => expect(mocks.rpc).toHaveBeenCalledWith(
      "supplier_payables_gl_reconciliation",
      { p_company_id: "company-1", p_as_of_date: "2026-11-30" },
    ));
  });
});
