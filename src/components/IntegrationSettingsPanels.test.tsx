// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";

const mocks = vi.hoisted(() => ({
  snapshot: null as null | { values: Record<string, unknown>; configured: Record<string, boolean> },
  user: null as null | { roles: string[] },
  loading: false,
  error: null as string | null,
  refreshError: null as string | null,
  refetch: vi.fn(),
  updateSetting: vi.fn(),
  fetchIntegrationSettings: vi.fn(),
  fetcher: null as null | (() => Promise<unknown>),
  fetchDeps: [] as unknown[],
}));

vi.mock("@/lib/useFetch", () => ({
  useFetch: (fetcher: () => Promise<unknown>, deps: unknown[]) => {
    mocks.fetcher = fetcher;
    mocks.fetchDeps = deps;
    return {
      data: mocks.snapshot,
      loading: mocks.loading,
      error: mocks.error,
      refreshError: mocks.refreshError,
      refetch: mocks.refetch,
    };
  },
}));

vi.mock("@/lib/auth", () => ({
  useAuth: () => ({ user: mocks.user }),
}));

vi.mock("@/lib/api", () => ({
  fetchIntegrationSettings: mocks.fetchIntegrationSettings,
  updateSetting: mocks.updateSetting,
}));

import { OnyxIntegrationSettingsPanel, WhatsAppIntegrationSettingsPanel } from "./IntegrationSettingsPanels";

beforeEach(() => {
  mocks.snapshot = {
    values: {
      onyx_client_id: "client-123",
      whatsapp_business_phone: "+967700000000",
      whatsapp_notify_order_created: true,
    },
    configured: {
      onyx_client_key: true,
      whatsapp_meta_access_token: true,
      whatsapp_webhook_verify_token: false,
    },
  };
  mocks.user = { roles: ["admin"] };
  mocks.loading = false;
  mocks.error = null;
  mocks.refreshError = null;
  mocks.refetch.mockReset().mockResolvedValue(undefined);
  mocks.updateSetting.mockReset().mockResolvedValue(undefined);
  mocks.fetchIntegrationSettings.mockReset().mockResolvedValue(mocks.snapshot);
  mocks.fetcher = null;
  mocks.fetchDeps = [];
});

afterEach(() => cleanup());

describe("admin integration settings", () => {
  it("loads organization-scoped settings and never places an existing secret in an input", () => {
    const { container } = render(<OnyxIntegrationSettingsPanel />);

    expect(screen.getByLabelText("Client ID")).toHaveValue("client-123");

    const clientKey = screen.getByLabelText("Client Key");
    expect(clientKey).toHaveAttribute("type", "password");
    expect(clientKey).toHaveValue("");
    expect(screen.getByText("يوجد سجل إعداد؛ لا تُقرأ القيمة في المتصفح.")).toBeInTheDocument();
    expect(container).not.toHaveTextContent("a-real-secret-value");
  });

  it("loads secret-presence metadata only for an administrator and allows credential replacement", async () => {
    render(<WhatsAppIntegrationSettingsPanel />);

    expect(mocks.fetcher).toBeTypeOf("function");
    expect(mocks.fetchDeps).toEqual([true]);
    await mocks.fetcher?.();
    expect(mocks.fetchIntegrationSettings).toHaveBeenCalledWith(true);

    const token = screen.getByLabelText("Meta Access Token");
    expect(token).toHaveAttribute("type", "password");
    expect(token).toHaveValue("");
    expect(token).toBeEnabled();
    expect(screen.getByText("يوجد سجل إعداد؛ لا تُقرأ القيمة في المتصفح.")).toBeInTheDocument();

    const row = token.closest(".setting-row");
    if (!row) throw new Error("Expected the secret field to be inside its setting row.");
    const replace = within(row as HTMLElement).getByRole("button", { name: "استبدال" });
    expect(replace).toBeDisabled();

    fireEvent.change(token, { target: { value: "replacement-token" } });
    expect(replace).toBeEnabled();
    fireEvent.click(replace);

    await waitFor(() => {
      expect(mocks.updateSetting).toHaveBeenCalledWith(
        "whatsapp_meta_access_token",
        "replacement-token",
        "integrations",
      );
      expect(mocks.refetch).toHaveBeenCalled();
      expect(token).toHaveValue("");
    });
  });

  it("does not request secret-presence metadata or enable credential editing for staff", async () => {
    mocks.user = { roles: ["staff"] };
    if (!mocks.snapshot) throw new Error("Expected the non-secret integration fixture to exist.");
    // The staff fetcher intentionally receives no credential-presence metadata.
    mocks.snapshot.configured = {
      onyx_client_key: false,
      whatsapp_meta_access_token: false,
      whatsapp_webhook_verify_token: false,
    };
    render(<WhatsAppIntegrationSettingsPanel />);

    expect(mocks.fetcher).toBeTypeOf("function");
    expect(mocks.fetchDeps).toEqual([false]);
    await mocks.fetcher?.();
    expect(mocks.fetchIntegrationSettings).toHaveBeenCalledWith(false);

    const token = screen.getByLabelText("Meta Access Token");
    expect(token).toHaveValue("");
    expect(token).toBeDisabled();
    expect(screen.queryByText("يوجد سجل إعداد؛ لا تُقرأ القيمة في المتصفح.")).not.toBeInTheDocument();
    const row = token.closest(".setting-row");
    if (!row) throw new Error("Expected the secret field to be inside its setting row.");
    expect(within(row as HTMLElement).getByRole("button", { name: "حفظ" })).toBeDisabled();
    expect(mocks.updateSetting).not.toHaveBeenCalled();
  });

  it("saves a non-secret integration value through the existing settings service", async () => {
    render(<WhatsAppIntegrationSettingsPanel />);

    const phone = screen.getByLabelText("رقم المتجر الرسمي");
    fireEvent.change(phone, { target: { value: "+967711111111" } });
    const row = phone.closest(".setting-row");
    if (!row) throw new Error("Expected the phone field to be inside its setting row.");
    fireEvent.click(within(row as HTMLElement).getByRole("button", { name: "حفظ" }));

    await waitFor(() => {
      expect(mocks.updateSetting).toHaveBeenCalledWith(
        "whatsapp_business_phone",
        "+967711111111",
        "integrations",
      );
      expect(mocks.refetch).toHaveBeenCalled();
    });
  });

  it("shows a safe save error instead of leaving an unhandled rejection", async () => {
    mocks.updateSetting.mockRejectedValueOnce(new Error("database detail must not be displayed"));
    render(<WhatsAppIntegrationSettingsPanel />);

    const phone = screen.getByLabelText("رقم المتجر الرسمي");
    fireEvent.change(phone, { target: { value: "+967711111111" } });
    const row = phone.closest(".setting-row");
    if (!row) throw new Error("Expected the phone field to be inside its setting row.");
    fireEvent.click(within(row as HTMLElement).getByRole("button", { name: "حفظ" }));

    expect(await screen.findByRole("alert")).toHaveTextContent(
      "تعذر حفظ الإعداد. تحقق من الصلاحية والاتصال ثم حاول مجدداً.",
    );
    expect(screen.queryByText("database detail must not be displayed")).not.toBeInTheDocument();
  });

  it("keeps every setting read-only for roles outside admin and manager", () => {
    mocks.user = { roles: ["staff"] };
    render(<WhatsAppIntegrationSettingsPanel />);

    expect(screen.getByLabelText("رقم المتجر الرسمي")).toBeDisabled();
    expect(screen.getByLabelText("Meta Access Token")).toBeDisabled();
    expect(screen.getByRole("checkbox", { name: "قالب تأكيد الطلب عند وصول طلب جديد" })).toBeDisabled();
    expect(screen.getByText(/هذه الإعدادات للمدير أو مسؤول المؤسسة فقط/)).toBeInTheDocument();
  });

  it("offers a retry when the organization settings cannot be loaded", () => {
    mocks.snapshot = null;
    mocks.error = "temporarily unavailable";
    render(<OnyxIntegrationSettingsPanel />);

    expect(screen.getByRole("alert")).toHaveTextContent("تعذر تحميل إعدادات التكامل");
    expect(screen.getByRole("button", { name: "إعادة المحاولة" })).toBeEnabled();
  });
});
