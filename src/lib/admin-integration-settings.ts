// Integration credential metadata and values are governed by the dedicated database RLS rule.
export const ADMIN_INTEGRATION_SECRET_SETTING_KEYS = [
  'onyx_client_key',
  'onyx_app_key',
  'onyx_token',
  'onyx_private_key',
  'whatsapp_meta_access_token',
  'whatsapp_webhook_verify_token',
] as const;

export const INTEGRATION_SETTING_VALUE_KEYS = [
  'onyx_api_url', 'onyx_client_id', 'onyx_channel_id', 'onyx_public_key', 'onyx_webhook_url',
  'onyx_register_new_items', 'onyx_refresh_price', 'onyx_refresh_avl_qty', 'onyx_storefront_orders_ingestion',
  'onyx_order_storage_method', 'onyx_pricing_currency', 'onyx_price_level', 'onyx_stock_sync_percent',
  'onyx_reservation_hours', 'onyx_order_expiry_days', 'onyx_order_type', 'onyx_priority_fulfillment',
  'onyx_warehouse_mapping', 'onyx_default_warehouse', 'onyx_groups', 'onyx_accounts', 'onyx_sales_rep',
  'onyx_collector', 'onyx_authorized_user', 'onyx_live_mode', 'whatsapp_business_phone', 'whatsapp_business_phone_number_id',
  'whatsapp_webhook_url', 'whatsapp_notify_order_created', 'whatsapp_notify_order_status', 'whatsapp_notify_admin_sales',
] as const;


export interface IntegrationSettingsSnapshot {
  values: Record<string, unknown>;
  configured: Record<string, boolean>;
}

const integrationSecretKeySet: ReadonlySet<string> = new Set(ADMIN_INTEGRATION_SECRET_SETTING_KEYS);

export function isAdminIntegrationSecretSettingKey(key: string): boolean {
  return integrationSecretKeySet.has(key);
}

