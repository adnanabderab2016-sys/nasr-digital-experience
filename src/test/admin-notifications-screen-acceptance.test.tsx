// @vitest-environment jsdom
import '@testing-library/jest-dom/vitest';
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import type { Notification } from "@/lib/types";

const mocks = vi.hoisted(() => ({
  fetchNotifications: vi.fn(),
  fetchOlderNotifications: vi.fn(),
  markAllNotificationsRead: vi.fn(),
  markNotificationRead: vi.fn(),
  refetch: vi.fn(),
  useFetch: vi.fn(),
}));

vi.mock("@/lib/api", async (importOriginal) => {
  const actual = await importOriginal<typeof import("@/lib/api")>();
  return {
    ...actual,
    fetchNotifications: mocks.fetchNotifications,
    fetchOlderNotifications: mocks.fetchOlderNotifications,
    markAllNotificationsRead: mocks.markAllNotificationsRead,
    markNotificationRead: mocks.markNotificationRead,
  };
});

vi.mock("@/lib/useFetch", () => ({ useFetch: mocks.useFetch }));

import { Notifications } from "@/components/AdminPages";

const unreadNotice: Notification = {
  id: "notice-001",
  organization_id: "org-001",
  profile_id: "profile-001",
  title: "طلب يحتاج متابعة",
  body: "تم إنشاء طلب يحتاج مراجعة.",
  type: "order",
  is_read: false,
  created_at: "2026-10-24T10:00:00.000Z",
};
const readNotice: Notification = {
  ...unreadNotice,
  id: "notice-002",
  title: "تحديث إعدادات",
  body: null,
  is_read: true,
};

function showState(data: Notification[] | null, options?: { loading?: boolean; error?: string | null }) {
  mocks.useFetch.mockReturnValue({
    data,
    loading: options?.loading ?? false,
    error: options?.error ?? null,
    refetch: mocks.refetch,
  });
}

describe("admin notifications live screen acceptance", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.refetch.mockResolvedValue(undefined);
    mocks.markAllNotificationsRead.mockResolvedValue(undefined);
    mocks.markNotificationRead.mockResolvedValue(undefined);
  });

  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it("does not report an unknown notification count as zero during loading or error", () => {
    showState(null, { loading: true });
    const { rerender } = render(<Notifications onNotice={vi.fn()} onOpenTask={vi.fn()} />);
    expect(screen.getByText("جار تحميل البيانات...")).toBeInTheDocument();
    expect(screen.getByText("عدد التنبيهات غير متاح")).toBeInTheDocument();
    expect(screen.queryByText(/0 تنبيه/)).not.toBeInTheDocument();

    showState(null, { error: "تعذر الوصول إلى الخدمة" });
    rerender(<Notifications onNotice={vi.fn()} onOpenTask={vi.fn()} />);
    expect(screen.getByText(/تعذر تحميل البيانات\. تعذر الوصول إلى الخدمة/)).toBeInTheDocument();
    expect(screen.getByText("عدد التنبيهات غير متاح")).toBeInTheDocument();
    expect(screen.queryByText(/0 تنبيه/)).not.toBeInTheDocument();
  });

  it("renders a first-class empty state when the server confirms there are no notifications", () => {
    showState([]);
    render(<Notifications onNotice={vi.fn()} onOpenTask={vi.fn()} />);
    expect(screen.getByText("لا توجد تنبيهات حالياً.")).toBeInTheDocument();
    expect(screen.getByText("0 تنبيه — 0 غير مقروء")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "تعليم الكل كمقروء" })).not.toBeInTheDocument();
  });

  it("does not convert a missing notification response into an empty list", () => {
    showState(null);
    render(<Notifications onNotice={vi.fn()} onOpenTask={vi.fn()} />);
    expect(screen.getByText("تعذر التحقق من التنبيهات؛ حدّث البيانات.")).toBeInTheDocument();
    expect(screen.getByText("عدد التنبيهات غير متاح")).toBeInTheDocument();
    expect(screen.queryByText("لا توجد تنبيهات حالياً.")).not.toBeInTheDocument();
  });

  it("marks a single unread notification as read with mouse or keyboard and reports failures", async () => {
    showState([unreadNotice, readNotice]);
    const onNotice = vi.fn();
    const onOpenTask = vi.fn();
    render(<Notifications onNotice={onNotice} onOpenTask={onOpenTask} />);

    const unread = screen.getByRole("button", { name: "تعليم التنبيه كمقروء: طلب يحتاج متابعة" });
    unread.focus();
    fireEvent.keyDown(unread, { key: "Enter" });
    fireEvent.click(unread);
    await waitFor(() => expect(mocks.markNotificationRead).toHaveBeenCalledWith("notice-001"));
    expect(mocks.refetch).toHaveBeenCalled();
    expect(screen.getByText("تحديث إعدادات")).toBeInTheDocument();

    mocks.markNotificationRead.mockRejectedValueOnce(new Error("تعذر حفظ حالة القراءة"));
    fireEvent.click(unread);
    await waitFor(() => expect(onNotice).toHaveBeenCalledWith("تعذر حفظ حالة القراءة"));
  });

  it("marks all notifications read only after the mutation succeeds and reports server errors", async () => {
    showState([unreadNotice, readNotice]);
    const onNotice = vi.fn();
    const onOpenTask = vi.fn();
    render(<Notifications onNotice={onNotice} onOpenTask={onOpenTask} />);

    fireEvent.click(screen.getByRole("button", { name: "تعليم الكل كمقروء" }));
    await waitFor(() => expect(mocks.markAllNotificationsRead).toHaveBeenCalledTimes(1));
    await waitFor(() => expect(onNotice).toHaveBeenCalledWith("تم تعليم الكل كمقروء"));
    expect(mocks.refetch).toHaveBeenCalled();

    mocks.markAllNotificationsRead.mockRejectedValueOnce(new Error("رفض الخادم العملية"));
    fireEvent.click(screen.getByRole("button", { name: "تعليم الكل كمقروء" }));
    await waitFor(() => expect(onNotice).toHaveBeenCalledWith("رفض الخادم العملية"));
  });

  it("filters paginated notification rows by read state without altering the cursor source", () => {
    showState([unreadNotice, readNotice]);
    render(<Notifications onNotice={vi.fn()} onOpenTask={vi.fn()} />);

    expect(screen.getByText("طلب يحتاج متابعة")).toBeInTheDocument();
    expect(screen.getByText("تحديث إعدادات")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "غير مقروء (1)" }));
    expect(screen.getByText("طلب يحتاج متابعة")).toBeInTheDocument();
    expect(screen.queryByText("تحديث إعدادات")).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "مقروء (1)" }));
    expect(screen.getByText("تحديث إعدادات")).toBeInTheDocument();
    expect(screen.queryByText("طلب يحتاج متابعة")).not.toBeInTheDocument();
  });

  it("filters real notification rows by type without changing the read-state filters", () => {
    const stockNotice: Notification = {
      ...readNotice,
      id: "notice-stock-001",
      type: "stock",
      title: "انخفاض رصيد المخزون",
    };
    showState([unreadNotice, stockNotice]);
    render(<Notifications onNotice={vi.fn()} onOpenTask={vi.fn()} />);

    expect(screen.getByText("طلب يحتاج متابعة")).toBeInTheDocument();
    expect(screen.getByText("انخفاض رصيد المخزون")).toBeInTheDocument();
    fireEvent.change(screen.getByLabelText("نوع التنبيه ضمن المعروض"), { target: { value: "stock" } });
    expect(screen.getByText("انخفاض رصيد المخزون")).toBeInTheDocument();
    expect(screen.queryByText("طلب يحتاج متابعة")).not.toBeInTheDocument();
    expect(screen.getByRole("button", { name: "الكل (2)" })).toHaveAttribute("aria-pressed", "true");
    expect(screen.getByText("يعرض 1 من 2 تنبيه محمّل")).toBeInTheDocument();
  });

  it("searches loaded notification title and body and distinguishes no matches from an empty source", () => {
    showState([unreadNotice, readNotice]);
    render(<Notifications onNotice={vi.fn()} onOpenTask={vi.fn()} />);

    const search = screen.getByRole("searchbox", { name: "بحث في التنبيهات" });
    fireEvent.change(search, { target: { value: "مراجعة" } });
    expect(screen.getByText("طلب يحتاج متابعة")).toBeInTheDocument();
    expect(screen.queryByText("تحديث إعدادات")).not.toBeInTheDocument();

    fireEvent.change(search, { target: { value: "لا توجد مطابقة" } });
    expect(screen.getByText("لا توجد تنبيهات تطابق البحث أو التصفية الحالية ضمن الصفحات المحمّلة.")).toBeInTheDocument();
  });

  it("loads older notification pages with the server's stable timestamp/UUID cursor and deduplicates IDs", async () => {
    const firstPage = Array.from({ length: 30 }, (_, index) => ({
      ...unreadNotice,
      id: `notice-page-1-${index + 1}`,
      title: `تنبيه الصفحة الأولى ${index + 1}`,
      created_at: new Date(Date.parse(unreadNotice.created_at) - index * 60_000).toISOString(),
      is_read: index > 0,
    }));
    const olderNotice: Notification = {
      ...readNotice,
      id: "notice-page-2-001",
      title: "تنبيه من صفحة أقدم",
      created_at: "2026-10-23T10:00:00.000Z",
    };
    showState(firstPage);
    mocks.fetchOlderNotifications.mockResolvedValueOnce([firstPage[29], olderNotice]);
    render(<Notifications onNotice={vi.fn()} onOpenTask={vi.fn()} />);

    fireEvent.click(screen.getByRole("button", { name: "تحميل التنبيهات الأقدم" }));
    await waitFor(() => expect(mocks.fetchOlderNotifications).toHaveBeenCalledWith({
      createdAt: firstPage[29].created_at,
      id: firstPage[29].id,
    }));
    expect(await screen.findByText("تنبيه من صفحة أقدم")).toBeInTheDocument();
    expect(screen.getAllByText(firstPage[29].title)).toHaveLength(1);
    expect(screen.queryByRole("button", { name: "تحميل التنبيهات الأقدم" })).not.toBeInTheDocument();
    expect(screen.getByText(/31 تنبيه معروض/)).toBeInTheDocument();
  });

  it("keeps the older cursor available after a read failure and allows a real retry", async () => {
    const firstPage = Array.from({ length: 30 }, (_, index) => ({
      ...unreadNotice,
      id: `notice-retry-${index + 1}`,
      title: `تنبيه قابل للترقيم ${index + 1}`,
      created_at: new Date(Date.parse(unreadNotice.created_at) - index * 60_000).toISOString(),
    }));
    showState(firstPage);
    mocks.fetchOlderNotifications
      .mockRejectedValueOnce(new Error("raw provider details must not be shown"))
      .mockResolvedValueOnce([]);

    render(<Notifications onNotice={vi.fn()} onOpenTask={vi.fn()} />);
    fireEvent.click(screen.getByRole("button", { name: "تحميل التنبيهات الأقدم" }));

    expect(await screen.findByRole("alert")).toHaveTextContent("تعذر تحميل التنبيهات الأقدم من المصدر");
    expect(screen.getByRole("alert")).not.toHaveTextContent("raw provider details");
    fireEvent.click(screen.getByRole("button", { name: "إعادة محاولة تحميل الأقدم" }));
    await waitFor(() => expect(mocks.fetchOlderNotifications).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(screen.queryByRole("button", { name: "إعادة محاولة تحميل الأقدم" })).not.toBeInTheDocument());
  });

  it("does not offer cursor pagination when the source returns fewer than one full page", () => {
    showState([unreadNotice, readNotice]);
    render(<Notifications onNotice={vi.fn()} onOpenTask={vi.fn()} />);
    expect(screen.queryByRole("button", { name: /تحميل التنبيهات الأقدم/ })).not.toBeInTheDocument();
  });


  it("does not retain previously loaded notification pages when the source account changes", async () => {
    const firstPage = Array.from({ length: 30 }, (_, index) => ({
      ...unreadNotice,
      id: `notice-account-a-${index + 1}`,
      title: `حساب أ · تنبيه ${index + 1}`,
      created_at: new Date(Date.parse(unreadNotice.created_at) - index * 60_000).toISOString(),
    }));
    const olderNotice: Notification = {
      ...readNotice,
      id: "notice-account-a-older",
      title: "تنبيه خاص بالحساب أ",
    };
    showState(firstPage);
    mocks.fetchOlderNotifications.mockResolvedValueOnce([olderNotice]);
    const onNotice = vi.fn();
    const onOpenTask = vi.fn();
    const view = render(<Notifications onNotice={onNotice} onOpenTask={onOpenTask} />);

    fireEvent.click(screen.getByRole("button", { name: "تحميل التنبيهات الأقدم" }));
    expect(await screen.findByText("تنبيه خاص بالحساب أ")).toBeInTheDocument();
    fireEvent.change(screen.getByLabelText("نوع التنبيه ضمن المعروض"), { target: { value: "order" } });
    fireEvent.change(screen.getByRole("searchbox", { name: "بحث في التنبيهات" }), { target: { value: "حساب أ" } });

    showState([{
      ...unreadNotice,
      id: "notice-account-b",
      organization_id: "org-002",
      profile_id: "profile-002",
      type: "stock",
      title: "تنبيه الحساب ب",
    }]);
    view.rerender(<Notifications onNotice={onNotice} onOpenTask={onOpenTask} />);

    expect(await screen.findByText("تنبيه الحساب ب")).toBeInTheDocument();
    expect(screen.queryByText("تنبيه خاص بالحساب أ")).not.toBeInTheDocument();
    expect(screen.getByText("1 تنبيه معروض — 1 غير مقروء ضمن المعروض")).toBeInTheDocument();
    await waitFor(() => {
      expect(screen.getByLabelText("نوع التنبيه ضمن المعروض")).toHaveValue("all");
      expect(screen.getByRole("searchbox", { name: "بحث في التنبيهات" })).toHaveValue("");
    });
  });


  it("keeps loaded older pages during a refresh of the same organization and profile", async () => {
    const firstPage = Array.from({ length: 30 }, (_, index) => ({
      ...unreadNotice,
      id: `notice-same-scope-${index + 1}`,
      title: `تنبيه الحساب الحالي ${index + 1}`,
      created_at: new Date(Date.parse(unreadNotice.created_at) - index * 60_000).toISOString(),
    }));
    const olderNotice: Notification = {
      ...readNotice,
      id: "notice-same-scope-older",
      title: "تنبيه أقدم محفوظ للحساب نفسه",
      created_at: "2026-10-23T10:00:00.000Z",
    };
    showState(firstPage);
    mocks.fetchOlderNotifications.mockResolvedValueOnce([olderNotice]);
    const onNotice = vi.fn();
    const onOpenTask = vi.fn();
    const view = render(<Notifications onNotice={onNotice} onOpenTask={onOpenTask} />);

    fireEvent.click(screen.getByRole("button", { name: "تحميل التنبيهات الأقدم" }));
    expect(await screen.findByText("تنبيه أقدم محفوظ للحساب نفسه")).toBeInTheDocument();

    showState(firstPage.map((item) => ({ ...item })));
    view.rerender(<Notifications onNotice={onNotice} onOpenTask={onOpenTask} />);
    expect(screen.getByText("تنبيه أقدم محفوظ للحساب نفسه")).toBeInTheDocument();
  });


  it("updates loaded older notification read state only after server confirmation", async () => {
    const firstPage = Array.from({ length: 30 }, (_, index) => ({
      ...readNotice,
      id: `notice-read-page-${index + 1}`,
      title: `إشعار مقروء ${index + 1}`,
      created_at: new Date(Date.parse(readNotice.created_at) - index * 60_000).toISOString(),
    }));
    const olderUnreadA: Notification = {
      ...unreadNotice,
      id: "notice-older-unread-a",
      title: "إشعار قديم غير مقروء أ",
    };
    const olderUnreadB: Notification = {
      ...unreadNotice,
      id: "notice-older-unread-b",
      title: "إشعار قديم غير مقروء ب",
      created_at: "2026-10-23T10:00:00.000Z",
    };
    showState(firstPage);
    mocks.fetchOlderNotifications.mockResolvedValueOnce([olderUnreadA, olderUnreadB]);
    render(<Notifications onNotice={vi.fn()} onOpenTask={vi.fn()} />);

    fireEvent.click(screen.getByRole("button", { name: "تحميل التنبيهات الأقدم" }));
    expect(await screen.findByText("إشعار قديم غير مقروء أ")).toBeInTheDocument();
    expect(screen.getByText("32 تنبيه معروض — 2 غير مقروء ضمن المعروض")).toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "تعليم التنبيه كمقروء: إشعار قديم غير مقروء أ" }));
    await waitFor(() => expect(mocks.markNotificationRead).toHaveBeenCalledWith("notice-older-unread-a"));
    expect(screen.getByText("32 تنبيه معروض — 1 غير مقروء ضمن المعروض")).toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "تعليم الكل كمقروء" }));
    await waitFor(() => expect(mocks.markAllNotificationsRead).toHaveBeenCalledTimes(1));
    expect(screen.getByText("32 تنبيه معروض — 0 غير مقروء ضمن المعروض")).toBeInTheDocument();
  });

});
