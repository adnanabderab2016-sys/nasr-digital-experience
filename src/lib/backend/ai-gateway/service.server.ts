import { createBackendClient as createClient } from "@/lib/backend/runtime-client";
import { readBoundedTextBody } from "../_shared/bounded-body.ts";
import { buildGeminiRequestConfig, estimateCost, estimateInputTokens, hasHardZeroCostRates, isSafeProviderBaseUrl, parseProviderResponse, runProviderCandidates, sanitizeAiQuestion, summarizeAiProviderAttempts, type AiProvider, type AiProviderCandidate, type AiCostRates } from "./logic.ts";
import { chooseFreeAiRoute, type FreeProviderQuota, type FreeQuotaEvidence } from "../../intelligence/free-ai-policy.ts";
import { sessionIdFromVerifiedJwt, verifiedActivePromptContent } from "../../intelligence/active-ai-prompt-runtime.ts";
type Runtime={env:{get(n:string):string|undefined};serve(h:(r:Request)=>Response|Promise<Response>):void};
type Settings={status:string;primary_provider:AiProvider;primary_model:string;primary_base_url:string;fallback_enabled:boolean;fallback_provider:AiProvider;fallback_model:string;fallback_base_url:string};
type Candidate=AiProviderCandidate;
export function createAiService(env: Record<string, string | undefined>) {
const d = { env: { get: (name: string) => env[name] } };
const SYSTEM="أجب بالعربية. ليس لديك بيانات مباشرة من قاعدة بيانات متجر الأغبري. لا تخمّن أسعاراً أو طلبات أو أرصدة أو مخزوناً؛ وجّه تلك الأسئلة إلى الشاشات الموثقة. لا تنفذ إجراءات مالية أو تغيّر بيانات. قدّم إرشاداً عاماً وميّز الحقيقة عن الافتراض.";
// Fail closed until a tenant-derived, server-verified free-quota registry and read RPC exist.
// Provider settings, secret presence and estimated cost rates are not proof of a free tier.
const FREE_PROVIDER_QUOTAS: FreeProviderQuota[] = [];
const FREE_QUOTA_EVIDENCE: FreeQuotaEvidence[] = [];
const SAFE="لم تتوفر إجابة خارجية موثوقة الآن. أستطيع تقديم إرشاد عام، أما الأسعار والطلبات والفواتير والمخزون الفعلي فتأكد منها من الشاشات الموثقة داخل متجر الأغبري.";
function reply(payload:Record<string,unknown>,status=200){return new Response(JSON.stringify(payload),{status,headers:{"content-type":"application/json; charset=utf-8","cache-control":"no-store","access-control-allow-origin":"*","access-control-allow-headers":"authorization, apikey, x-client-info, content-type","access-control-allow-methods":"POST, OPTIONS"}});}
function rates(provider:AiProvider):AiCostRates|null {
 const p=provider==="gemini"?"AI_GEMINI":"AI_OPENAI_COMPATIBLE",a=d?.env.get(p+"_INPUT_COST_PER_1K"),b=d?.env.get(p+"_OUTPUT_COST_PER_1K");
 if(a===undefined||b===undefined||a.trim()===""||b.trim()==="")return null;
 const inputPerThousand=Number(a),outputPerThousand=Number(b);
 return Number.isFinite(inputPerThousand)&&inputPerThousand>=0&&Number.isFinite(outputPerThousand)&&outputPerThousand>=0?{inputPerThousand,outputPerThousand}:null;
}
function candidate(provider:AiProvider,model:string,baseUrl:string,fallback:boolean):Candidate|null {
 const key=d?.env.get(provider==="gemini"?"AI_GEMINI_API_KEY":"AI_OPENAI_COMPATIBLE_API_KEY")?.trim(),r=rates(provider);
 if(!key||!r||!hasHardZeroCostRates(r)||!model.trim()||!isSafeProviderBaseUrl(baseUrl, provider))return null;
 return {provider,model,baseUrl:baseUrl.replace(/\/+$/,""),key,rates:r,fallback};
}
function cleanText(value:string){let out="";for(const c of value){const n=c.charCodeAt(0);if((n<32&&n!==9&&n!==10)||n===127)continue;out+=c;}return out.trim().slice(0,5000);}
async function activeSystemPrompt(db:ReturnType<typeof createClient>,userId:string,sessionId:string):Promise<string>{
 const {data,error}=await db.rpc("get_active_ai_prompt",{p_user_id:userId,p_session_id:sessionId,p_prompt_key:"assistant.system"});
 if(error){
  console.error("AI active prompt lookup failed",{code:(error as {code?:string}).code??"unknown"});
  throw new Error("active_prompt_source_unavailable");
 }
 if(data===null||data===undefined)return SYSTEM;
 return verifiedActivePromptContent(data);
}
async function callProvider(c:Candidate,q:string,signal:AbortSignal,systemPrompt:string){
 let url:URL,headers:Record<string,string>,payload:unknown;
 if(c.provider==="openai_compatible"){
  url=new URL(c.baseUrl+"/chat/completions");headers={"content-type":"application/json",authorization:"Bearer "+c.key};
  payload={model:c.model,messages:[{role:"system",content:systemPrompt},{role:"user",content:q}],temperature:0.2,max_tokens:384};
 }else{
  const request=buildGeminiRequestConfig(c.baseUrl,c.model,c.key);
  url=request.url;headers=request.headers;
  payload={systemInstruction:{parts:[{text:systemPrompt}]},contents:[{role:"user",parts:[{text:q}]}],generationConfig:{temperature:0.2,maxOutputTokens:384}};
 }
 const r=await fetch(url,{method:"POST",headers,body:JSON.stringify(payload),signal});
 if(!r.ok)throw new Error("provider_http_"+r.status);
 return parseProviderResponse(c.provider,await r.json());
}
return async(request: Request)=>{
 if(request.method==="OPTIONS")return new Response(null,{status:204,headers:{"access-control-allow-origin":"*","access-control-allow-headers":"authorization, apikey, x-client-info, content-type","access-control-allow-methods":"POST, OPTIONS"}});
 if(request.method!=="POST")return reply({error:"method_not_allowed"},405);
 const bearer=/^Bearer\s+(.+)$/i.exec(request.headers.get("authorization")??"");
 const endpoint=d.env.get("SUPABASE_URL"),serviceKey=d.env.get("SUPABASE_SERVICE_ROLE_KEY");
 if(!bearer)return reply({error:"unauthorized"},401);
 if(!endpoint||!serviceKey)return reply({error:"gateway_not_configured"},503);
 const db=createClient(endpoint,serviceKey,{auth:{persistSession:false,autoRefreshToken:false,detectSessionInUrl:false}});
 const {data:authData,error:authError}=await db.auth.getUser(bearer[1]);
 if(authError||!authData.user)return reply({error:"unauthorized"},401);
 const bodyRead = await readBoundedTextBody(request.body, 4096, request.headers.get("content-length"));
 if (!bodyRead.ok) {
  if (bodyRead.reason === "too_large") return reply({ error: "request_too_large" }, 413);
  return reply({ error: bodyRead.reason === "invalid_utf8" ? "invalid_json" : "invalid_request" }, 400);
 }
 const raw = bodyRead.text;
 let parsed:unknown;try{parsed=JSON.parse(raw);}catch{return reply({error:"invalid_json"},400);}
 if(!parsed||typeof parsed!=="object"||Array.isArray(parsed))return reply({error:"invalid_request"},400);
 const body=parsed as Record<string,unknown>,action=body.action==="test_connection"?"test_connection":body.action==="ask"?"ask":null;
 if(!action)return reply({error:"unsupported_action"},400);
 const {data:profile,error:profileError}=await db.from("profiles").select("id,organization_id").eq("auth_user_id",authData.user.id).eq("is_active",true).maybeSingle();
 if(profileError||!profile?.id||!profile.organization_id)return reply({error:"active_profile_required"},403);
 if(action==="test_connection"){
  const {data:roles,error}=await db.from("user_roles").select("role").eq("profile_id",profile.id);
  if(error||!Array.isArray(roles)||!roles.some((r:{role?:string})=>r.role==="admin"||r.role==="manager"))return reply({error:"administrator_or_manager_required"},403);
 }
 const currentSessionId=sessionIdFromVerifiedJwt(bearer[1]);
 if(!currentSessionId)return reply({error:"unauthorized"},401);
 let systemPrompt:string;
 try{systemPrompt=await activeSystemPrompt(db,authData.user.id,currentSessionId);}
 catch{return reply({error:"prompt_runtime_unavailable"},503);}
 const input=action==="test_connection"?{ok:true as const,question:"Reply with exactly: Aghbari AI gateway connection confirmed."}:sanitizeAiQuestion(body.question);
 if(!input.ok)return reply({error:input.reason},400);
 const requestId=crypto.randomUUID();
 const {data:configRaw,error:configError}=await db.rpc("get_ai_gateway_runtime_config",{p_user_id:authData.user.id});
 if(configError){
  console.error("AI config RPC failed",{code:(configError as {code?:string}).code??"unknown"});
  const logged=await db.rpc("record_ai_gateway_no_provider_attempt",{p_user_id:authData.user.id,p_request_id:requestId,p_reason:"gateway_configuration_failed"});
  if(logged.error){console.error("AI outcome ledger failed",{code:(logged.error as {code?:string}).code??"unknown"});return reply({error:"usage_accounting_failed"},503);}
  return reply({error:"gateway_configuration_failed"},503);
 }
 const config=configRaw as Settings|null;
 if(!config||config.status!=="enabled"){
  const logged=await db.rpc("record_ai_gateway_no_provider_attempt",{p_user_id:authData.user.id,p_request_id:requestId,p_reason:"ai_disabled"});
  if(logged.error){console.error("AI outcome ledger failed",{code:(logged.error as {code?:string}).code??"unknown"});return reply({error:"usage_accounting_failed"},503);}
  return reply({status:"fallback",mode:"MODEL_UNAVAILABLE",reason:"ai_disabled",answer:SAFE});
 }
 const primary=candidate(config.primary_provider,config.primary_model,config.primary_base_url,false);
 const fallback=config.fallback_enabled?candidate(config.fallback_provider,config.fallback_model,config.fallback_base_url,true):null;
 const configuredCandidates=[primary,fallback].filter((value):value is Candidate=>value!==null);
 const freeRoute=chooseFreeAiRoute({
  question:input.question,
  sanitize:sanitizeAiQuestion,
  asOf:new Date().toISOString(),
  providers:configuredCandidates.flatMap(value=>FREE_PROVIDER_QUOTAS.filter(quota=>quota.provider===value.provider&&quota.model===value.model)),
  quotaEvidence:FREE_QUOTA_EVIDENCE,
  // The in-app deterministic engine is separate; this Edge handler must not claim to run it.
  ruleEngineAvailable:false,
 });
 if(freeRoute.mode!=="MODEL"||freeRoute.eligibleProviders.length===0){
  const logged=await db.rpc("record_ai_gateway_no_provider_attempt",{p_user_id:authData.user.id,p_request_id:requestId,p_reason:"provider_not_configured"});
  if(logged.error){console.error("AI outcome ledger failed",{code:(logged.error as {code?:string}).code??"unknown"});return reply({error:"usage_accounting_failed"},503);}
  return action==="test_connection"
   ?reply({error:"no_verified_free_provider",reason:freeRoute.reason},424)
   :reply({status:"fallback",mode:"MODEL_UNAVAILABLE",reason:freeRoute.reason,answer:SAFE});
 }
 const attempts=freeRoute.eligibleProviders.flatMap((eligible,index)=>{
  const match=configuredCandidates.find(value=>value.provider===eligible.provider&&value.model===eligible.model);
  return match?[{...match,fallback:match.fallback||index>0}]:[];
 });
 if(!attempts.length||attempts.some(value=>!hasHardZeroCostRates(value.rates))){
  const logged=await db.rpc("record_ai_gateway_no_provider_attempt",{p_user_id:authData.user.id,p_request_id:requestId,p_reason:"provider_not_configured"});
  if(logged.error){console.error("AI outcome ledger failed",{code:(logged.error as {code?:string}).code??"unknown"});return reply({error:"usage_accounting_failed"},503);}
  return action==="test_connection"
   ?reply({error:"verified_provider_configuration_missing"},424)
   :reply({status:"fallback",mode:"MODEL_UNAVAILABLE",reason:"verified_provider_configuration_missing",answer:SAFE});
 }
 const outputEstimate=action==="test_connection"?64:384,inputEstimate=estimateInputTokens(input.question,SYSTEM.length);
 const reservedCostEstimate=attempts.reduce((sum,c)=>sum+estimateCost(inputEstimate,outputEstimate,c.rates),0);
 const {data:reservedRaw,error:reserveError}=await db.rpc("reserve_ai_gateway_usage",{p_user_id:authData.user.id,p_request_id:requestId,p_estimated_input_tokens:inputEstimate*attempts.length,p_estimated_output_tokens:outputEstimate*attempts.length,p_estimated_cost:Number(reservedCostEstimate.toFixed(6))});
 if(reserveError){console.error("AI quota reserve failed",{code:(reserveError as {code?:string}).code??"unknown"});return reply({error:"quota_reservation_failed"},503);}
 const reservation=reservedRaw as Record<string,unknown>|null;
 if(!reservation||reservation.status!=="reserved"||typeof reservation.reservation_id!=="string"){
  const reason=reservation?.status==="quota_exceeded"?"quota_exceeded":reservation?.status==="disabled"?"ai_disabled":"request_not_reserved";
  if(reason==="ai_disabled"){
   const logged=await db.rpc("record_ai_gateway_no_provider_attempt",{p_user_id:authData.user.id,p_request_id:requestId,p_reason:"quota_reservation_disabled"});
   if(logged.error){console.error("AI outcome ledger failed",{code:(logged.error as {code?:string}).code??"unknown"});return reply({error:"usage_accounting_failed"},503);}
  }
  return action==="test_connection"?reply({error:reason},reason==="quota_exceeded"?429:503):reply({status:"fallback",mode:"MODEL_UNAVAILABLE",reason,answer:SAFE});
 }
 const started=Date.now();
 const providerRun=await runProviderCandidates(attempts,input.question,(candidateValue,question,signal)=>callProvider(candidateValue,question,signal,systemPrompt),action==="test_connection"?10000:15000);
 const {result,used,attempts:providerAttempts}=providerRun;
 const summary=summarizeAiProviderAttempts(providerAttempts),failedAttempt=providerAttempts.some((a)=>a.status==="failed");
 const fallbackUsed=Boolean(used?.fallback),last=used??attempts[attempts.length-1];
 const quotaInputTokens=failedAttempt?inputEstimate*attempts.length:(result?.usage.inputTokens??0);
 const quotaOutputTokens=failedAttempt?outputEstimate*attempts.length:(result?.usage.outputTokens??0);
 const estimatedCost=failedAttempt?reservedCostEstimate:(result&&used?estimateCost(result.usage.inputTokens,result.usage.outputTokens,used.rates):reservedCostEstimate);
 const attemptPayload=providerAttempts.map((a)=>({provider:a.provider,model:a.model,fallback:a.fallback,status:a.status,
  elapsed_ms:a.elapsedMs,observed_input_tokens:a.observedInputTokens,observed_output_tokens:a.observedOutputTokens,
  estimated_cost:a.estimatedCost,error_code:a.errorCode}));
 const {error:recordError}=await db.rpc("complete_ai_gateway_usage_v2",{
  p_reservation_id:reservation.reservation_id,p_input_tokens:Math.min(quotaInputTokens,2000000),
  p_output_tokens:Math.min(quotaOutputTokens,100000),p_estimated_cost:Math.min(Number(estimatedCost.toFixed(6)),10000),
  p_execution_time_ms:Math.min(Math.max(0,Date.now()-started),600000),
  p_provider:last?.provider ?? "gemini",p_model_name:last?.model ?? "",p_result_status:result?(fallbackUsed?"fallback":"completed"):"failed",
  p_fallback_used:fallbackUsed||(!result&&attempts.length>1),
  p_observed_input_tokens:summary.observedInputTokens,p_observed_output_tokens:summary.observedOutputTokens,
  p_usage_measurement_status:summary.status,p_provider_attempts:attemptPayload,
 });
 if(recordError){console.error("AI usage ledger finalization failed",{code:(recordError as {code?:string}).code??"unknown"});return reply({error:"usage_accounting_failed"},500);}
 if(!result||!used)return action==="test_connection"?reply({error:"provider_connection_failed"},502):reply({status:"fallback",mode:"MODEL_UNAVAILABLE",reason:"provider_unavailable",answer:SAFE});
 if(action==="test_connection")return reply({status:"connection_ok",provider:used.provider,model:used.model,fallback_used:fallbackUsed});
 return reply({status:fallbackUsed?"fallback":"completed",mode:"MODEL",answer:cleanText(result.text),provider:used.provider,model:used.model,fallback_used:fallbackUsed});
};

}
