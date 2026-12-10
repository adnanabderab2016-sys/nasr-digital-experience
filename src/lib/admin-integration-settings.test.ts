import { describe, expect, it } from 'vitest';
import {
  ADMIN_INTEGRATION_SECRET_SETTING_KEYS,
  INTEGRATION_SETTING_VALUE_KEYS,
  isAdminIntegrationSecretSettingKey,
} from './admin-integration-settings';

describe('admin integration settings authorization guard', () => {
  it('recognizes exactly the configured integration credential keys', () => {
    expect(ADMIN_INTEGRATION_SECRET_SETTING_KEYS).toHaveLength(6);
    for (const key of ADMIN_INTEGRATION_SECRET_SETTING_KEYS) {
      expect(isAdminIntegrationSecretSettingKey(key)).toBe(true);
    }
  });

  it('keeps ordinary allowlisted integration settings writable', () => {
    expect(INTEGRATION_SETTING_VALUE_KEYS).toContain('whatsapp_business_phone');
    expect(INTEGRATION_SETTING_VALUE_KEYS).toContain('onyx_live_mode');
    for (const key of INTEGRATION_SETTING_VALUE_KEYS) {
      expect(isAdminIntegrationSecretSettingKey(key)).toBe(false);
    }
  });

  it('keeps the secret keys disjoint from every browser-readable integration setting', () => {
    const readable = new Set<string>(INTEGRATION_SETTING_VALUE_KEYS);
    for (const secretKey of ADMIN_INTEGRATION_SECRET_SETTING_KEYS) {
      expect(readable.has(secretKey)).toBe(false);
    }
    expect(INTEGRATION_SETTING_VALUE_KEYS).toHaveLength(31);
  });

  it('does not classify unrelated settings as integration credentials', () => {
    expect(isAdminIntegrationSecretSettingKey('storefront_theme')).toBe(false);
  });
});
