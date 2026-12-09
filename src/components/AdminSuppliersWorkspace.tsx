import { useAuth } from "@/lib/auth";
import { Suppliers } from "@/components/AdminPages";
import { SupplierFinancialWorkspaceHub } from "@/components/SupplierFinancialWorkspaceHub";

export interface AdminSuppliersWorkspaceProps {
  onNotice: (message: string) => void;
  initialSearch?: string;
  initialSupplierInvoiceId?: string;
}

/**
 * Keep supplier master-data management and supplier financial operations in
 * the same admin destination. The hub repeats its own role check; this parent
 * gate avoids rendering a finance entry point for non-finance roles.
 */
export function AdminSuppliersWorkspace({
  onNotice,
  initialSearch,
  initialSupplierInvoiceId,
}: AdminSuppliersWorkspaceProps) {
  const { user } = useAuth();
  const canManageSupplierFinance = Boolean(user?.roles.some((role) =>
    role === "admin" || role === "manager" || role === "accountant"
  ));

  return (
    <>
      <Suppliers
        onNotice={onNotice}
        {...(initialSearch !== undefined ? { initialSearch } : {})}
        {...(initialSupplierInvoiceId !== undefined ? { initialSupplierInvoiceId } : {})}
      />
      {canManageSupplierFinance ? (
        <SupplierFinancialWorkspaceHub {...(initialSupplierInvoiceId !== undefined ? { initialSupplierInvoiceId } : {})} />
      ) : null}
    </>
  );
}
