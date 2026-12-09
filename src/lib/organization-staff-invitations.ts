import { supabase } from "@/lib/supabase";

export const ORGANIZATION_STAFF_INVITATION_ROLES = [
  "manager",
  "staff",
  "accountant",
  "customer_manager",
] as const;

export type OrganizationStaffInvitationRole =
  (typeof ORGANIZATION_STAFF_INVITATION_ROLES)[number];

export type OrganizationStaffInvitationStatus =
  | "pending"
  | "accepted"
  | "revoked"
  | "expired";

export type OrganizationStaffInvitation = {
  invitation_id: string;
  invited_email: string;
  invited_role: OrganizationStaffInvitationRole;
  status: OrganizationStaffInvitationStatus;
  expires_at: string;
  created_at: string;
  accepted_at: string | null;
  account_created: boolean;
  account_linked: boolean;
};

export type CreatedOrganizationStaffInvitation = {
  invitation_id: string;
  invited_email: string;
  invited_role: OrganizationStaffInvitationRole;
  token: string;
  expires_at: string;
  url: string;
};

const UUID_PATTERN =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const TOKEN_PATTERN = /^[0-9a-f]{64}$/i;
const EMAIL_PATTERN = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const ROLE_SET = new Set<string>(ORGANIZATION_STAFF_INVITATION_ROLES);
const STATUS_SET = new Set<OrganizationStaffInvitationStatus>([
  "pending",
  "accepted",
  "revoked",
  "expired",
]);
const MAX_EXPIRY_CLOCK_SKEW_MS = 5 * 60 * 1000;

function asRecord(value: unknown): Record<string, unknown> {
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    throw new Error("استجابة الخادم غير صالحة.");
  }
  return value as Record<string, unknown>;
}

function requiredString(value: unknown, message: string): string {
  if (typeof value !== "string" || value.length === 0) throw new Error(message);
  return value;
}

function validDate(value: unknown, message: string): string {
  const date = requiredString(value, message);
  if (!Number.isFinite(Date.parse(date))) throw new Error(message);
  return date;
}

export function normalizeStaffInvitationEmail(value: string): string {
  const email = value.trim().toLowerCase();
  if (!EMAIL_PATTERN.test(email) || email.length > 254) {
    throw new Error("أدخل بريداً إلكترونياً صحيحاً لا يتجاوز 254 حرفاً.");
  }
  return email;
}

export async function createOrganizationStaffInvitation(
  email: string,
  role: OrganizationStaffInvitationRole,
  expiresHours = 72,
): Promise<CreatedOrganizationStaffInvitation> {
  const normalizedEmail = normalizeStaffInvitationEmail(email);
  if (!ROLE_SET.has(role)) throw new Error("دور الموظف المطلوب غير مسموح.");
  if (!Number.isSafeInteger(expiresHours) || expiresHours < 1 || expiresHours > 168) {
    throw new Error("مدة صلاحية الدعوة يجب أن تكون بين ساعة و168 ساعة.");
  }

  const requestStartedAt = Date.now();
  const { data, error } = await supabase.rpc("create_organization_staff_invitation", {
    p_email: normalizedEmail,
    p_role: role,
    p_expires_hours: expiresHours,
  });
  if (error) throw new Error(error.message || "تعذر إنشاء دعوة الموظف.");

  const row = asRecord(data);
  const invitationId = requiredString(row.invitation_id, "لم يؤكد الخادم إنشاء الدعوة.");
  const returnedEmail = requiredString(row.invited_email, "بريد الدعوة الذي أعاده الخادم غير صالح.");
  const returnedRole = requiredString(row.invited_role, "دور الدعوة الذي أعاده الخادم غير صالح.");
  const token = requiredString(row.token, "لم يرجع الخادم رمز الدعوة.");
  const expiresAt = validDate(row.expires_at, "وقت انتهاء الدعوة غير صالح.");
  const expiryMs = Date.parse(expiresAt);
  const maximumExpiry =
    requestStartedAt + expiresHours * 60 * 60 * 1000 + MAX_EXPIRY_CLOCK_SKEW_MS;

  if (
    !UUID_PATTERN.test(invitationId) ||
    returnedEmail !== normalizedEmail ||
    returnedRole !== role ||
    !TOKEN_PATTERN.test(token) ||
    expiryMs <= Date.now() ||
    expiryMs > maximumExpiry
  ) {
    throw new Error("لم يؤكد الخادم إنشاء دعوة مطابقة للبريد والدور والمدة المطلوبة.");
  }

  const url = new URL("/staff/activate/" + token.toLowerCase(), window.location.origin).toString();
  return {
    invitation_id: invitationId,
    invited_email: returnedEmail,
    invited_role: role,
    token: token.toLowerCase(),
    expires_at: expiresAt,
    url,
  };
}

export async function fetchOrganizationStaffInvitations(): Promise<
  OrganizationStaffInvitation[]
> {
  const { data, error } = await supabase.rpc("list_organization_staff_invitations");
  if (error) throw new Error(error.message || "تعذر تحميل سجل دعوات الموظفين.");
  if (!Array.isArray(data) || data.length > 100) {
    throw new Error("أعاد الخادم سجل دعوات غير صالح.");
  }

  return data.map((value): OrganizationStaffInvitation => {
    const row = asRecord(value);
    const invitationId = requiredString(row.invitation_id, "معرّف الدعوة غير صالح.");
    const email = requiredString(row.invited_email, "بريد الدعوة غير صالح.");
    const role = requiredString(row.invited_role, "دور الدعوة غير صالح.");
    const status = requiredString(row.status, "حالة الدعوة غير صالحة.");
    if (
      !UUID_PATTERN.test(invitationId) ||
      !EMAIL_PATTERN.test(email) ||
      !ROLE_SET.has(role) ||
      !STATUS_SET.has(status as OrganizationStaffInvitationStatus) ||
      typeof row.account_created !== "boolean" ||
      typeof row.account_linked !== "boolean" ||
      !(row.accepted_at === null || typeof row.accepted_at === "string")
    ) {
      throw new Error("تحتوي استجابة سجل الدعوات على بيانات غير متطابقة.");
    }

    return {
      invitation_id: invitationId,
      invited_email: email,
      invited_role: role as OrganizationStaffInvitationRole,
      status: status as OrganizationStaffInvitationStatus,
      expires_at: validDate(row.expires_at, "تاريخ انتهاء الدعوة غير صالح."),
      created_at: validDate(row.created_at, "تاريخ إنشاء الدعوة غير صالح."),
      accepted_at: row.accepted_at === null
        ? null
        : validDate(row.accepted_at, "تاريخ قبول الدعوة غير صالح."),
      account_created: row.account_created,
      account_linked: row.account_linked,
    };
  });
}

export async function revokeOrganizationStaffInvitation(invitationId: string): Promise<void> {
  if (!UUID_PATTERN.test(invitationId)) throw new Error("معرّف الدعوة غير صالح.");
  const { data, error } = await supabase.rpc("revoke_organization_staff_invitation", {
    p_invitation_id: invitationId,
  });
  if (error) throw new Error(error.message || "تعذر إلغاء دعوة الموظف.");
  if (data !== true) throw new Error("لم يؤكد الخادم إلغاء الدعوة.");
}

export async function acceptOrganizationStaffInvitation(
  token: string,
): Promise<{
  invitation_id: string;
  profile_id: string;
  email: string;
  role: OrganizationStaffInvitationRole;
  replayed: boolean;
}> {
  if (!TOKEN_PATTERN.test(token)) throw new Error("رابط دعوة الموظف غير صالح.");
  const { data, error } = await supabase.rpc("accept_organization_staff_invitation", {
    p_token: token.toLowerCase(),
  });
  if (error) throw new Error(error.message || "تعذر قبول دعوة الموظف.");

  const row = asRecord(data);
  const invitationId = requiredString(row.invitation_id, "لم يؤكد الخادم قبول الدعوة.");
  const profileId = requiredString(row.profile_id, "ملف الموظف غير مثبت في استجابة الخادم.");
  const email = requiredString(row.email, "بريد الموظف غير مثبت في استجابة الخادم.");
  const role = requiredString(row.role, "دور الموظف غير مثبت في استجابة الخادم.");
  if (
    !UUID_PATTERN.test(invitationId) ||
    !UUID_PATTERN.test(profileId) ||
    !EMAIL_PATTERN.test(email) ||
    !ROLE_SET.has(role) ||
    row.status !== "accepted" ||
    typeof row.replayed !== "boolean"
  ) {
    throw new Error("لم يؤكد الخادم قبول دعوة الموظف بصورة صحيحة.");
  }

  return {
    invitation_id: invitationId,
    profile_id: profileId,
    email,
    role: role as OrganizationStaffInvitationRole,
    replayed: row.replayed,
  };
}
