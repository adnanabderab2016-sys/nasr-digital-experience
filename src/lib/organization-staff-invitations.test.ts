// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { supabase } from "@/lib/supabase";
import {
  acceptOrganizationStaffInvitation,
  createOrganizationStaffInvitation,
  fetchOrganizationStaffInvitations,
  normalizeStaffInvitationEmail,
  revokeOrganizationStaffInvitation,
} from "./organization-staff-invitations";

vi.mock("@/lib/supabase", () => ({
  supabase: { rpc: vi.fn() },
}));

const invitationId = "11111111-1111-4111-8111-111111111111";
const profileId = "22222222-2222-4222-8222-222222222222";
const token = "a".repeat(64);

beforeEach(() => vi.clearAllMocks());
afterEach(() => vi.restoreAllMocks());

describe("organization staff invitation RPC contract", () => {
  it("normalizes and bounds email before sending it to the server", () => {
    expect(normalizeStaffInvitationEmail("  Worker@Example.Invalid  "))
      .toBe("worker@example.invalid");
    expect(() => normalizeStaffInvitationEmail("not-an-email")).toThrow();
    expect(() => normalizeStaffInvitationEmail("a".repeat(250) + "@example.invalid"))
      .toThrow();
  });

  it("accepts only the exact server-confirmed role, email, token and expiry", async () => {
    vi.mocked(supabase.rpc).mockResolvedValue({
      data: {
        invitation_id: invitationId,
        invited_email: "worker@example.invalid",
        invited_role: "staff",
        token,
        expires_at: new Date(Date.now() + 24 * 60 * 60 * 1000).toISOString(),
      },
      error: null,
    } as never);

    const result = await createOrganizationStaffInvitation(
      " Worker@Example.Invalid ",
      "staff",
      24,
    );

    expect(supabase.rpc).toHaveBeenCalledWith("create_organization_staff_invitation", {
      p_email: "worker@example.invalid",
      p_role: "staff",
      p_expires_hours: 24,
    });
    expect(result.url).toContain("/staff/activate/" + token);
    expect(result.token).toBe(token);
  });

  it("rejects a server response that changes the invited role or token shape", async () => {
    vi.mocked(supabase.rpc).mockResolvedValue({
      data: {
        invitation_id: invitationId,
        invited_email: "worker@example.invalid",
        invited_role: "admin",
        token: "short",
        expires_at: new Date(Date.now() + 60 * 60 * 1000).toISOString(),
      },
      error: null,
    } as never);

    await expect(
      createOrganizationStaffInvitation("worker@example.invalid", "staff", 1),
    ).rejects.toThrow();
  });

  it("never accepts a replay result for another profile or a non-accepted status", async () => {
    vi.mocked(supabase.rpc).mockResolvedValue({
      data: {
        invitation_id: invitationId,
        profile_id: profileId,
        email: "worker@example.invalid",
        role: "staff",
        status: "pending",
        replayed: true,
      },
      error: null,
    } as never);

    await expect(acceptOrganizationStaffInvitation(token)).rejects.toThrow();
    expect(supabase.rpc).toHaveBeenCalledWith(
      "accept_organization_staff_invitation",
      { p_token: token },
    );
  });

  it("rejects untrusted invite ledger shapes and non-true revoke acknowledgements", async () => {
    vi.mocked(supabase.rpc)
      .mockResolvedValueOnce({ data: [{ ...{
        invitation_id: invitationId,
        invited_email: "worker@example.invalid",
        invited_role: "admin",
        status: "pending",
        expires_at: new Date().toISOString(),
        created_at: new Date().toISOString(),
        accepted_at: null,
        account_created: false,
        account_linked: false,
      }}], error: null } as never)
      .mockResolvedValueOnce({ data: false, error: null } as never);

    await expect(fetchOrganizationStaffInvitations()).rejects.toThrow();
    await expect(revokeOrganizationStaffInvitation(invitationId)).rejects.toThrow();
  });
});
