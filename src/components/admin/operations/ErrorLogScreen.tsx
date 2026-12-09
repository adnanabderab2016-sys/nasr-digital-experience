import { useEffect, useState } from "react";
import { AlertTriangle, ChevronLeft, ChevronRight, RefreshCw } from "lucide-react";
import {
  ADMIN_RUNTIME_ERROR_PAGE_SIZE,
  fetchAdminRuntimeErrorEvents,
  type AdminRuntimeErrorEvent,
} from "@/lib/admin-runtime-error-log";

function displayDate(value: string): string {
  const timestamp = Date.parse(value);
  if (!Number.isFinite(timestamp)) return "—";
  return new Date(timestamp).toLocaleString("ar-YE", {
    dateStyle: "medium",
    timeStyle: "short",
  });
}

export function ErrorLogScreen() {
  const [items, setItems] = useState<AdminRuntimeErrorEvent[]>([]);
  const [total, setTotal] = useState(0);
  const [page, setPage] = useState(0);
  const [errorName, setErrorName] = useState("all");
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [refreshKey, setRefreshKey] = useState(0);

  useEffect(() => {
    let active = true;
    setLoading(true);
    setError(null);

    void fetchAdminRuntimeErrorEvents({
      limit: ADMIN_RUNTIME_ERROR_PAGE_SIZE,
      offset: page * ADMIN_RUNTIME_ERROR_PAGE_SIZE,
      errorName: errorName === "all" ? null : errorName,
    }).then((result) => {
      if (!active) return;
      setItems(result.items);
      setTotal(result.total);
    }).catch((loadError: unknown) => {
      if (!active) return;
      setItems([]);
      setTotal(0);
      setError(loadError instanceof Error
        ? loadError.message
        : "تعذر تحميل سجل الأخطاء من المصدر الدائم.");
    }).finally(() => {
      if (active) setLoading(false);
    });

    return () => { active = false; };
  }, [page, errorName, refreshKey]);

  const pageCount = Math.max(1, Math.ceil(total / ADMIN_RUNTIME_ERROR_PAGE_SIZE));
  const firstRecord = total === 0 ? 0 : page * ADMIN_RUNTIME_ERROR_PAGE_SIZE + 1;
  const lastRecord = Math.min(total, (page + 1) * ADMIN_RUNTIME_ERROR_PAGE_SIZE);

  return (
    <section dir="rtl" aria-label="سجل الأخطاء" className="space-y-4">
      <header className="flex flex-wrap items-start justify-between gap-3">
        <div className="flex items-start gap-3">
          <AlertTriangle size={22} className="mt-1 text-muted-foreground" aria-hidden="true" />
          <div>
            <h2 className="text-lg font-semibold">سجل الأخطاء</h2>
            <p className="mt-1 text-sm text-muted-foreground">
              أحداث تشخيصية محفوظة من جلسات المؤسسة، مع عرض بيانات وصفية آمنة فقط.
            </p>
          </div>
        </div>
        <button type="button" onClick={() => setRefreshKey((value) => value + 1)} disabled={loading}
          className="inline-flex min-h-10 items-center gap-2 rounded-lg border px-3 py-2 text-sm disabled:opacity-50">
          <RefreshCw size={15} aria-hidden="true" />
          {loading ? "جارٍ التحديث…" : "تحديث السجل"}
        </button>
      </header>

      <div className="flex flex-wrap items-end justify-between gap-3 rounded-xl border p-3">
        <label className="grid min-w-52 gap-1 text-sm">
          <span className="font-medium">نوع الخطأ</span>
          <select value={errorName} onChange={(event) => {
            setErrorName(event.target.value);
            setPage(0);
          }} className="min-h-10 rounded-lg border bg-background px-3">
            <option value="all">كل الأنواع</option>
            <option value="Error">Error</option>
            <option value="TypeError">TypeError</option>
            <option value="RangeError">RangeError</option>
            <option value="ReferenceError">ReferenceError</option>
            <option value="SyntaxError">SyntaxError</option>
            <option value="ResponseError">ResponseError</option>
            <option value="UnknownError">UnknownError</option>
          </select>
        </label>
        <p className="text-sm text-muted-foreground" aria-live="polite">
          {loading ? "جارٍ تحميل السجلات…" : error ? "تعذر تأكيد عدد السجلات" :
            total === 0 ? "لا توجد سجلات محفوظة مطابقة." :
              `يعرض ${firstRecord}–${lastRecord} من ${total.toLocaleString("ar-YE")} حدث`}
        </p>
      </div>

      {error && (
        <div className="rounded-xl border border-destructive/40 p-4 text-sm" role="alert">
          <p className="font-semibold">تعذر عرض سجل الأخطاء</p>
          <p className="mt-1">{error}</p>
        </div>
      )}

      {loading && (
        <div className="rounded-xl border p-6 text-center text-sm text-muted-foreground" role="status">
          جارٍ جلب السجلات من المصدر المؤسسي…
        </div>
      )}

      {!loading && !error && items.length === 0 && (
        <div className="rounded-xl border border-dashed p-8 text-center text-sm text-muted-foreground" role="status">
          <AlertTriangle size={20} className="mx-auto mb-2" aria-hidden="true" />
          لا توجد أخطاء مسجلة ضمن المرشح الحالي.
        </div>
      )}

      {!loading && !error && items.length > 0 && (
        <div className="grid gap-3">
          {items.map((item) => (
            <article key={item.id} className="rounded-xl border p-3 sm:p-4">
              <div className="flex flex-wrap items-start justify-between gap-3">
                <div className="min-w-0">
                  <strong className="font-mono text-sm" dir="ltr">{item.error_name}</strong>
                  <p className="mt-1 text-sm text-muted-foreground">
                    نقطة الالتقاط: <code dir="ltr">{item.boundary ?? "غير محددة"}</code>
                  </p>
                </div>
                <span className="rounded-md border px-2 py-1 text-xs">
                  {item.http_status === null ? "لا توجد حالة HTTP" : `HTTP ${item.http_status}`}
                </span>
              </div>
              <div className="mt-3 flex flex-wrap gap-x-5 gap-y-1 text-xs text-muted-foreground">
                <span>المصدر: المتصفح</span>
                <time dateTime={item.created_at}>{displayDate(item.created_at)}</time>
              </div>
            </article>
          ))}
        </div>
      )}

      {!loading && !error && pageCount > 1 && (
        <nav className="flex items-center justify-center gap-3" aria-label="صفحات سجل الأخطاء">
          <button type="button" onClick={() => setPage((value) => Math.max(0, value - 1))}
            disabled={page === 0 || loading}
            className="inline-flex min-h-10 items-center gap-1 rounded-lg border px-3 text-sm disabled:opacity-40">
            <ChevronRight size={16} aria-hidden="true" /> السابق
          </button>
          <span className="text-sm text-muted-foreground" aria-live="polite">
            صفحة {page + 1} من {pageCount}
          </span>
          <button type="button" onClick={() => setPage((value) => Math.min(pageCount - 1, value + 1))}
            disabled={page + 1 >= pageCount || loading}
            className="inline-flex min-h-10 items-center gap-1 rounded-lg border px-3 text-sm disabled:opacity-40">
            التالي <ChevronLeft size={16} aria-hidden="true" />
          </button>
        </nav>
      )}

      <p className="text-xs leading-6 text-muted-foreground">
        لا يخزن السجل رسائل الخطأ أو Stack Trace أو روابط الصفحات أو رموز الجلسات أو حمولة الطلب أو بيانات العملاء. تحفظ هوية المؤسسة والمستخدم من جلسة المصادقة على الخادم، ويقتصر الاستعراض على admin وmanager؛ كما تُرفض الكتابة المباشرة وتُحدّ محاولات الإرسال لكل مستخدم.
      </p>
    </section>
  );
}
