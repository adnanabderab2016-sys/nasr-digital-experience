// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { StaffInvitationActivationPage } from "./StaffInvitationActivationPage";
import { useAuth } from "@/lib/auth";
import { acceptOrganizationStaffInvitation } from "@/lib/organization-staff-invitations";

vi.mock("@/lib/auth", () => ({ useAuth: vi.fn() }));
vi.mock("@/lib/organization-staff-invitations", () => ({
  acceptOrganizationStaffInvitation: vi.fn(),
}));

beforeEach(() => vi.clearAllMocks());
afterEach(() => cleanup());

describe("staff invitation activation", () => {
  it("accepts the token through the server and shows the server-confirmed role", async () => {
    vi.mocked(useAuth).mockReturnValue({
      user: {
        id: "auth-user",
        profileId: "profile-id",
        email: "worker@example.invalid",
        name: "موظف",
        roles: [],
        isStaff: false,
      },
      ready: true,
      loading: false,
      signIn: vi.fn(),
      signUp: vi.fn(),
      signOut: vi.fn(),
    } as unknown as ReturnType<typeof useAuth>);
    vi.mocked(acceptOrganizationStaffInvitation).mockResolvedValue({
      invitation_id: "11111111-1111-4111-8111-111111111111",
      profile_id: "22222222-2222-4222-8222-222222222222",
      email: "worker@example.invalid",
      role: "staff",
      replayed: false,
    });

    render(<StaffInvitationActivationPage token={"b".repeat(64)} />);
    fireEvent.click(screen.getByRole("button", { name: "تحقق من البريد وقبول الدعوة" }));

    await waitFor(() => {
      expect(acceptOrganizationStaffInvitation).toHaveBeenCalledWith("b".repeat(64));
    });
    expect(await screen.findByRole("heading", { name: "تم قبول دعوة الموظف" })).toBeInTheDocument();
    expect(screen.getByText(/موظف تشغيل/)).toBeInTheDocument();
  });


  it("offers a local sign-out path when a different account is active", async () => {
    const signOut = vi.fn().mockResolvedValue(undefined);
    vi.mocked(useAuth).mockReturnValue({
      user: {
        id: "other-auth-user",
        profileId: "other-profile",
        email: "other@example.invalid",
        name: "مستخدم آخر",
        roles: ["customer"],
        isStaff: false,
      },
      ready: true,
      loading: false,
      signIn: vi.fn(),
      signUp: vi.fn(),
      signOut,
    } as unknown as ReturnType<typeof useAuth>);

    render(<StaffInvitationActivationPage token={"c".repeat(64)} />);
    fireEvent.click(screen.getByRole("button", { name: "تسجيل الخروج واستخدام البريد المدعو" }));
    await waitFor(() => expect(signOut).toHaveBeenCalledTimes(1));
  });

  it("does not render the activation workflow for an invalid token", () => {
    vi.mocked(useAuth).mockReturnValue({
      user: null,
      ready: true,
      loading: false,
      signIn: vi.fn(),
      signUp: vi.fn(),
    } as unknown as ReturnType<typeof useAuth>);
    render(<StaffInvitationActivationPage token="invalid" />);
    expect(screen.getByRole("heading", { name: "رابط دعوة الموظف غير صالح" })).toBeInTheDocument();
    expect(acceptOrganizationStaffInvitation).not.toHaveBeenCalled();
  });
});
