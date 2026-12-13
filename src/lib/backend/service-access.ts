const STAFF = new Set(['admin', 'manager', 'staff', 'sales', 'sales_manager', 'inventory_manager', 'purchasing_manager', 'accountant', 'finance_manager']);
export function canAccessCommerceService(service: string, roles: readonly string[]): boolean {
  if (service === 'outbox-worker' || service === 'erp-read-sync') return roles.some(role => role === 'admin' || role === 'manager');
  if (service === 'product-image-upload') return roles.some(role => role === 'admin' || role === 'manager' || role === 'staff');
  if (service === 'async-export-worker' || service === 'async-export-download') return roles.some(role => STAFF.has(role));
  return service === 'ai-gateway';
}
