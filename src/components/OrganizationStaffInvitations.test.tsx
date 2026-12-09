// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  createOrganizationStaffInvitation,
  fetchOrganizationStaffInvitations,
  revokeOrganizationStaffInvitation,
} from "@/lib/organization-staff-invitations";
import { OrganizationStaffInvitations } from "./OrganizationStaffInvitations";

vi.mock("@/lib/organization-staff-invitations", () => ({
  createOrganizationStaffInvitation: vi.fn(),
  fetchOrganizationStaffInvitations: vi.fn(),
  revokeOrganizationStaffInvitation: vi.fn(),
}));

afterEach(() => cleanup());

const invitation = {
  invitation_id: "11111111-1111-4111-8111-111111111111",
  invited_email: "worker@example.invalid",
  invited_role: "staff" as const,
  status: "pending" as const,
  expires_at: "2026-12-09T12:00:00.000Z",
  created_at: "2026-12-08T12:00:00.000Z",
  accepted_at: null,
  account_created: false,
  account_linked: false,
};

describe("organization staff invitations", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    vi.mocked(fetchOrganizationStaffInvitations).mockResolvedValue([]);
    vi.mocked(createOrganizationStaffInvitation).mockResolvedValue({
      invitation_id: invitation.invitation_id,
      invited_email: "worker@example.invalid",
      invited_role: "accountant",
      token: "a".repeat(64),
      expires_at: invitation.expires_at,
      url: "https://aghbari.example.invalid/staff/activate/" + "a".repeat(64),
    });
    vi.mocked(revokeOrganizationStaffInvitation).mockResolvedValue();
  });

  it("creates a one-time role-bound link and tells the admin no email was sent", async () => {
    render(<OrganizationStaffInvitations />);
    expect(await screen.findByText("لا توجد دعوات موظفين مسجلة لهذه المؤسسة.")).toBeInTheDocument();

    fireEvent.change(screen.getByLabelText("البريد الإلكتروني للموظف"), {
      target: { value: " Worker@Example.Invalid " },
    });
    fireEvent.change(screen.getByLabelText("الدور المطلوب"), {
      target: { value: "accountant" },
    });
    fireEvent.change(screen.getByLabelText("مدة صلاحية الرابط (ساعة)"), {
      target: { value: "48" },
    });
    fireEvent.click(screen.getByRole("button", { name: "إنشاء رابط دعوة" }));

    await waitFor(() => {
      expect(createOrganizationStaffInvitation).toHaveBeenCalledWith(
        "Worker@Example.Invalid",
        "accountant",
        48,
      );
    });
    expect(await screen.findByLabelText("رابط الدعوة — يظهر هنا مرة واحدة فقط"))
      .toHaveValue("https://aghbari.example.invalid/staff/activate/" + "a".repeat(64));
    expect(screen.getByText(/لم يُرسل بريد تلقائي/)).toBeInTheDocument();
    expect(fetchOrganizationStaffInvitations).toHaveBeenCalled();
  });

  it("requires a second explicit action before revoking a pending invitation", async () => {
    vi.mocked(fetchOrganizationStaffInvitations)
      .mockResolvedValueOnce([invitation])
      .mockResolvedValueOnce([]);
    render(<OrganizationStaffInvitations />);

    expect(await screen.findByText("worker@example.invalid")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "إلغاء الدعوة" }));
    expect(screen.getByRole("button", { name: "تأكيد الإلغاء" })).toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "تأكيد الإلغاء" }));
    await waitFor(() => {
      expect(revokeOrganizationStaffInvitation).toHaveBeenCalledWith(invitation.invitation_id);
    });
    expect(await screen.findByText("لا توجد دعوات موظفين مسجلة لهذه المؤسسة.")).toBeInTheDocument();
  });
});
