export type ReferenceSourceReadinessStatus =
  | "BLOCKED_NO_PERSISTENT_SOURCE"
  | "BLOCKED_NO_TENANT_SAFE_READ_CONTRACT"
  | "BLOCKED_NO_SAFE_REPOSITORY_READ_SOURCE"
  | "PERSISTENT_SOURCE_ADMIN_ONLY"
  | "PERSISTENT_SOURCE_ADMIN_MANAGER_READ_ONLY";

export interface ReferenceSourceReadiness {
  id: "ai_audit" | "prompt_persistence" | "error_log" | "developer_tools";
  title: string;
  status: ReferenceSourceReadinessStatus;
  source: string;
  detail: string;
}

/**
 * Source-contract assessment for the isolated reference-model workstream.
 * These entries are explicit source capabilities, not sample records or runtime events.
 */
export const REFERENCE_SOURCE_READINESS: readonly ReferenceSourceReadiness[] = [
  {
    id: "ai_audit",
    title: "تدقيق محاولات الذكاء",
    status: "PERSISTENT_SOURCE_ADMIN_MANAGER_READ_ONLY",
    source: "public.ai_usage_ledger · public.list_ai_gateway_audit()",
    detail: "تتوفر قراءة خادمية محدودة للمؤسسة الحالية ولأدوار admin/manager فقط، بحد أقصى 100 سجل للصفحة. يعيد العقد حقول المحاولة المسموحة فقط، ويستبعد نص السؤال والإجابة والحمولات والأسرار؛ التكلفة تقديرية والرموز غير المقاسة تبقى غير معلومة.",
  },
  {
    id: "prompt_persistence",
    title: "مكتبة Prompts وإصداراتها",
    status: "PERSISTENT_SOURCE_ADMIN_ONLY",
    source: "public.ai_prompt_versions · public.ai_prompt_audit_events · admin-only RPCs",
    detail: "تتوفر الآن نسخ PostgreSQL دائمة وبصمة SHA-256 ثابتة وسجل append-only. الإنشاء والمراجعة والاعتماد والتفعيل محكومة بـRPC خادمي، وفصل المنشئ عن المراجع والمفعّل. يتطلب الوصول دور admin وجلسة Auth نشطة داخل المؤسسة؛ لا توجد بيانات افتراضية مزروعة.",
  },
  {
    id: "error_log",
    title: "سجل أخطاء دائم",
    status: "PERSISTENT_SOURCE_ADMIN_MANAGER_READ_ONLY",
    source: "public.admin_runtime_error_events · public.list_admin_runtime_error_events() · public.record_admin_runtime_error_event()",
    detail: "مصدر دائم من PostgreSQL 17، مشتق من المؤسسة والملف الشخصي المرتبطين بجلسة Auth على الخادم. القراءة للمدير ومدير النظام فقط، والإرسال محدود المعدل ومكرر الطلبات آمن؛ تخزن قائمة حقول تشخيصية منقحة ولا تحفظ الرسائل أو Stack Trace أو الروابط أو الأسرار أو بيانات العميل.",
  },
  {
    id: "developer_tools",
    title: "أدوات المطور وتدقيق التغييرات",
    status: "BLOCKED_NO_SAFE_REPOSITORY_READ_SOURCE",
    source: "GitHub server-side connection",
    detail: "لا يوجد عقد تطبيق خادمي مقيد لقراءة المستودعات والفروع وSHA والاختبارات. لن تُعرض patches أو نتائج CI مخمّنة، ولن تُستخدم رموز داخل المتصفح.",
  },
] as const;
