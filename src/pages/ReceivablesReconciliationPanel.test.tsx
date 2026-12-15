import { fireEvent, render, screen, waitFor } from "@testing-library/react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { beforeEach, describe, expect, it, vi } from "vitest";
import ReceivablesReconciliationPanel from "./ReceivablesReconciliationPanel";

const mocks = vi.hoisted(() => ({ rpc: vi.fn() }));
vi.mock("../contexts/AuthContext", () => ({
  useAuth: () => ({
    client: { rpc: mocks.rpc },
    company: { id: "company-1", base_currency: "GHS" },
    permissions: ["accounting.read"],
    roleCode: "accountant",
  }),
}));

function renderPanel() {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  return render(<QueryClientProvider client={queryClient}><ReceivablesReconciliationPanel /></QueryClientProvider>);
}

describe("receivables reconciliation panel", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.rpc.mockResolvedValue({
      data: [{
        as_of_date: "2026-12-15",
        currency_code: "GHS",
        control_account_code: "1140",
        control_account_name: "Trade Receivables",
        subledger_balance: 225,
        gl_balance: 225,
        difference: 0,
        is_reconciled: true,
      }],
      error: null,
    });
  });

  it("shows matching subledger and general ledger balances", async () => {
    renderPanel();
    expect(await screen.findByText("Reconciled")).toBeInTheDocument();
    expect(screen.getByText("Customer subledger")).toBeInTheDocument();
    expect(screen.getByText("General Ledger · 1140")).toBeInTheDocument();
    await waitFor(() => expect(mocks.rpc).toHaveBeenCalledWith(
      "sales_receivables_gl_reconciliation",
      expect.objectContaining({ p_company_id: "company-1" }),
    ));
  });

  it("reruns the report when the reporting date changes", async () => {
    renderPanel();
    await screen.findByText("Reconciled");
    fireEvent.change(screen.getByLabelText("Reconciliation date"), { target: { value: "2026-11-30" } });
    await waitFor(() => expect(mocks.rpc).toHaveBeenCalledWith(
      "sales_receivables_gl_reconciliation",
      { p_company_id: "company-1", p_as_of_date: "2026-11-30" },
    ));
  });
});
