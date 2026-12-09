import { useEffect, useMemo, useState } from "react";
import {
  Activity,
  AlertTriangle,
  CheckCircle2,
  Clock3,
  RefreshCw,
  ShieldAlert,
  XCircle,
} from "lucide-react";
import {
  readAdminEngineObservations,
  type AdminEngineObservation,
  type AdminEngineObservationSnapshot,
} from "@/lib/admin-operation-engine-observations";
import { buildSystemHealthSnapshot } from "@/lib/intelligence/system-health";

function healthLabel(status: ReturnType<typeof buildSystemHealthSnapshot>["status"]): string {
  switch (status) {
    case "HEALTHY": return "سليم";
    case "DEGRADED": return "متدهور";
    case "UNAVAILABLE": return "غير متاح";
    default: return "غير مثبت";
  }
}

function sourcePresentation(item: AdminEngineObservation) {
  if (item.id === "ai" && item.sourceStatus === "READABLE") {
    return { label: "استجابة المصدر مؤكدة", icon: CheckCircle2 };
  }
  switch (item.sourceStatus) {
    case "READABLE":
      return { label: "المصدر مقروء", icon: CheckCircle2 };
    case "READABLE_EMPTY":
      return { label: "المصدر مقروء بلا سجلات", icon: Activity };
    case "DENIED":
      return { label: "محجوب بالصلاحية", icon: ShieldAlert };
    case "INVALID":
      return { label: "استجابة غير مطابقة", icon: AlertTriangle };
    case "TIMEOUT":
      return { label: "انتهت مهلة الفحص", icon: Clock3 };
    default:
      return { label: "المصدر غير متاح", icon: XCircle };
  }
}

function safeObservationSummary(item: AdminEngineObservation): string {
  if (item.id === "ai" && item.sourceStatus === "UNAVAILABLE") {
    return "تعذرت قراءة المصدر المعتمد حالياً.";
  }
  if (item.id === "ai" && item.sourceStatus === "TIMEOUT") {
    return "لم يستجب مصدر ميزانية بوابة الذكاء خلال المهلة المحددة.";
  }
  return item.summary;
}

/**
 * Source readability is not proof of a healthy runtime. The evidence-backed
 * health engine intentionally keeps every component UNKNOWN until a matching,
 * fresh, verified SYSTEM_PROBE EvidenceRecord exists.
 */
function buildObservedHealth(snapshot: AdminEngineObservationSnapshot) {
  const requiredComponents = snapshot.items.map((item) => item.id.toUpperCase() + "_SOURCE_READ");
  const probes = snapshot.items.map((item, index) => ({
    component: requiredComponents[index]!,
    status: item.sourceStatus === "UNAVAILABLE" || item.sourceStatus === "TIMEOUT"
      ? "UNAVAILABLE" as const
      : "UNKNOWN" as const,
    checkedAt: item.checkedAt,
    latencyMs: item.latencyMs,
    sourceEvidenceId: null,
    errorCode: item.sourceStatus === "READABLE" || item.sourceStatus === "READABLE_EMPTY"
      ? null
      : "SOURCE_" + item.sourceStatus,
    owner: null,
    freshForSeconds: 120,
  }));

  return buildSystemHealthSnapshot({
    asOf: snapshot.checkedAt,
    requiredComponents,
    probes,
    // The source reader returns current read metadata, not persistent verified EvidenceRecords.
    evidenceRecords: [],
  });
}

function formatTimestamp(value: string | null): string {
  return value ? new Date(value).toLocaleString("ar-YE") : "لا يوجد سجل زمني من المصدر";
}

export function SystemHealthScreen() {
  const [snapshot, setSnapshot] = useState<AdminEngineObservationSnapshot | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState(false);
  const [refreshKey, setRefreshKey] = useState(0);

  useEffect(() => {
    let active = true;
    setLoading(true);
    setSnapshot(null);
    setError(false);
    void readAdminEngineObservations()
      .then((value) => { if (active) setSnapshot(value); })
      .catch(() => { if (active) { setSnapshot(null); setError(true); } })
      .finally(() => { if (active) setLoading(false); });
    return () => { active = false; };
  }, [refreshKey]);

  const health = useMemo(
    () => snapshot ? buildObservedHealth(snapshot) : null,
    [snapshot],
  );
  const readableCount = snapshot?.items.filter(
    (item) => item.sourceStatus === "READABLE" || item.sourceStatus === "READABLE_EMPTY",
  ).length ?? 0;
  const unavailableCount = snapshot ? snapshot.items.length - readableCount : 0;

  return (
    <section dir="rtl" aria-label="صحة النظام" className="space-y-4">
      <header className="flex flex-wrap items-start justify-between gap-3">
        <div>
          <h2 className="text-lg font-semibold">صحة النظام</h2>
          <p className="mt-1 text-sm text-muted-foreground">
            خمس قراءات فعلية لمصادر التشغيل، مع فصل نجاح القراءة عن إثبات سلامة تنفيذ المحرك.
          </p>
        </div>
        <button
          type="button"
          onClick={() => setRefreshKey((value) => value + 1)}
          disabled={loading}
          className="inline-flex items-center gap-2 rounded-lg border px-3 py-2 text-sm disabled:opacity-50"
        >
          <RefreshCw size={15} aria-hidden="true" />
          {loading ? "جارٍ الفحص…" : "إعادة الفحص"}
        </button>
      </header>

      {loading && (
        <p role="status" className="rounded-lg border p-4 text-sm text-muted-foreground">
          جارٍ قراءة مصادر صحة النظام…
        </p>
      )}
      {error && (
        <p role="alert" className="rounded-lg border p-4 text-sm">
          تعذر إكمال دورة فحص المصادر. لم تُعرض بيانات قديمة أو حالة بديلة.
        </p>
      )}

      {snapshot && health && (
        <>
          <article className="rounded-xl border p-4" aria-live="polite">
            <div className="grid gap-3 sm:grid-cols-3">
              <div>
                <p className="text-xs text-muted-foreground">الحالة العامة المثبتة</p>
                <strong className="mt-1 block text-xl">{healthLabel(health.status)} · {health.status}</strong>
              </div>
              <div>
                <p className="text-xs text-muted-foreground">مصادر تمت قراءتها</p>
                <strong className="mt-1 block text-xl tabular-nums">{readableCount} / {snapshot.items.length}</strong>
              </div>
              <div>
                <p className="text-xs text-muted-foreground">مصادر لم تكتمل قراءتها</p>
                <strong className="mt-1 block text-xl tabular-nums">{unavailableCount}</strong>
              </div>
            </div>
            <p className="mt-3 text-sm text-muted-foreground">
              نجاح قراءة الإعدادات أو السجلات لا يثبت تنفيذ المحرك. لا تُعرض الحالة العامة كسليمة دون أدلة
              SYSTEM_PROBE حديثة وموثقة ومطابقة لكل مكوّن.
            </p>
            {health.warnings.length > 0 && (
              <p className="mt-2 text-xs text-muted-foreground">
                حدود الإثبات: {health.warnings.join("، ")}
              </p>
            )}
            <p className="mt-2 text-xs text-muted-foreground">
              آخر دورة فحص: <time dateTime={snapshot.checkedAt}>{new Date(snapshot.checkedAt).toLocaleString("ar-YE")}</time>
            </p>
          </article>

          {snapshot.items.length === 0 ? (
            <p role="status" className="rounded-lg border p-4 text-sm text-muted-foreground">
              لم تُرجع مصادر التشغيل أي عناصر للفحص.
            </p>
          ) : (
            <div className="grid gap-3 lg:grid-cols-2">
              {snapshot.items.map((item) => {
                const presentation = sourcePresentation(item);
                const StatusIcon = presentation.icon;
                return (
                  <article key={item.id} className="min-w-0 rounded-xl border p-4">
                    <div className="flex items-start justify-between gap-3">
                      <div className="flex min-w-0 items-start gap-2">
                        <span className="mt-0.5 text-muted-foreground">
                          <StatusIcon size={18} aria-hidden="true" />
                        </span>
                        <div className="min-w-0">
                          <h3 className="font-semibold">{item.title}</h3>
                          <code dir="ltr" className="mt-1 block break-all text-xs text-muted-foreground">{item.source}</code>
                        </div>
                      </div>
                      <span className="shrink-0 rounded-md border px-2 py-1 text-xs">{presentation.label}</span>
                    </div>
                    <p className="mt-3 text-sm leading-6">{safeObservationSummary(item)}</p>
                    <dl className="mt-3 grid gap-2 text-xs text-muted-foreground sm:grid-cols-2">
                      <div>
                        <dt>حالة تنفيذ المحرك</dt>
                        <dd className="font-semibold text-foreground">UNKNOWN — غير مثبتة</dd>
                      </div>
                      <div>
                        <dt>عدد السجلات</dt>
                        <dd>{item.recordCount === null ? "غير منطبق" : String(item.recordCount)}</dd>
                      </div>
                      <div>
                        <dt>زمن قراءة المصدر</dt>
                        <dd>{item.latencyMs === null ? "غير متاح" : item.latencyMs + " مللي ثانية"}</dd>
                      </div>
                      <div>
                        <dt>آخر سجل محفوظ</dt>
                        <dd>{formatTimestamp(item.latestRecordAt)}</dd>
                      </div>
                      <div className="sm:col-span-2">
                        <dt>وقت التحقق</dt>
                        <dd><time dateTime={item.checkedAt}>{new Date(item.checkedAt).toLocaleString("ar-YE")}</time></dd>
                      </div>
                    </dl>
                    <p className="mt-3 border-t pt-3 text-xs leading-6 text-muted-foreground">{item.boundary}</p>
                  </article>
                );
              })}
            </div>
          )}
        </>
      )}

      <p className="text-xs leading-6 text-muted-foreground">
        المصادر: دفعات الاستيراد، قواعد التسعير، ملخص ميزانية بوابة الذكاء، لقطات Onyx المحفوظة، وطلبات التصدير
        المرئية للحساب الحالي. الفحوص للقراءة فقط؛ لا تشغّل استيراداً أو تسعيراً أو تصديراً ولا تتصل بنظام Onyx
        أو مزود نموذج خارجي. حالة تنفيذ كل محرك تظل غير مثبتة دون probe مستقل ودليل خادمي موثق.
      </p>
    </section>
  );
}
