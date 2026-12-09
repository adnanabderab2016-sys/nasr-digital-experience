import {buildEvidencePassport} from "./evidence-passport";
import { timestampMicroseconds } from "./timestamp-precision";
import {decimalToMinorUnits,minorUnitsToNumber} from "./financial-precision";
import type {DataCompleteness,DataQuality,EvidencePeriod,EvidenceRecord,EvidenceStatus,MetricSnapshot} from "./types";

export interface CashflowScheduledEntry {id:string;direction:"INFLOW"|"OUTFLOW";dueDate:string;amount:MetricSnapshot}
export interface BuildCashflowForecastInput {
 id:string;generatedAt:string;asOf:string;evidenceRecords:EvidenceRecord[];openingBalances:MetricSnapshot[];
 entries:CashflowScheduledEntry[];scheduleStatus:EvidenceStatus;scheduleCompleteness:DataCompleteness;scheduleQuality:DataQuality;
 openingBalanceWarnings?:string[];
}
export interface CashflowForecastPoint {
 currency:string;horizonDays:7|30|90;period:EvidencePeriod;asOf:string;openingBalance:number|null;
 knownInflows:number|null;knownOutflows:number|null;projectedBalance:number|null;status:EvidenceStatus;scheduleComplete:boolean;
 formulaId:string;formulaVersion:string;evidenceIds:string[];formulaVersions:string[];warnings:string[];
}
export interface CashflowForecast {id:string;generatedAt:string;asOf:string;points:CashflowForecastPoint[];warnings:string[]}
const FORMULA_ID="cashflow.scheduled-net",FORMULA_VERSION="1.1.0";
const ISO_CURRENCY=/^[A-Z]{3}$/;
function addDays(day:string,days:number):string {const d=new Date(day+"T00:00:00.000Z");d.setUTCDate(d.getUTCDate()+days);return d.toISOString().slice(0,10)}
function parseDay(day:string):string|null {
 if(!/^\d{4}-\d{2}-\d{2}$/.test(day))return null;
 const d=new Date(day+"T00:00:00.000Z");return Number.isFinite(d.getTime())&&d.toISOString().slice(0,10)===day?day:null;
}
function strictTimestamp(value:unknown):bigint|null {
 return timestampMicroseconds(value);
}
function statusOf(status:EvidenceStatus,completeness:DataCompleteness,quality:DataQuality):EvidenceStatus {
 if(status==="UNVERIFIED"||quality==="INVALID")return "UNVERIFIED";
 if(status==="UNAVAILABLE")return "UNAVAILABLE";
 if(status==="NEEDS_REVIEW"||completeness!=="COMPLETE"||quality!=="ACCEPTABLE")return "NEEDS_REVIEW";
 return "VERIFIED";
}
function resolveCashflowPointStatus(
 opening:MetricSnapshot|undefined,
 openingValid:boolean,
 complete:boolean,
 scheduleStatus:EvidenceStatus,
):EvidenceStatus {
 if(!opening){
  if(complete)return "UNAVAILABLE";
  if(scheduleStatus==="UNVERIFIED")return "UNVERIFIED";
  if(scheduleStatus==="UNAVAILABLE")return "UNAVAILABLE";
  return "NEEDS_REVIEW";
 }
 if(!openingValid){
  if(opening.status==="UNVERIFIED")return "UNVERIFIED";
  if(opening.status==="UNAVAILABLE")return "UNAVAILABLE";
  return "NEEDS_REVIEW";
 }
 if(!complete)return scheduleStatus==="VERIFIED"?"NEEDS_REVIEW":scheduleStatus;
 return "VERIFIED";
}

/** Forecasts scheduled movements only; no probability, sales extrapolation or assumed collection rate. */
export function buildCashflowForecast(input:BuildCashflowForecastInput):CashflowForecast {
 const generatedAtMicros=strictTimestamp(input.generatedAt),asOfMicros=strictTimestamp(input.asOf);
 if(generatedAtMicros===null||asOfMicros===null||asOfMicros>generatedAtMicros)
  throw new Error("generatedAt and asOf must be valid timezone-qualified timestamps and asOf cannot be after generatedAt");
 const day=new Date(Date.parse(input.asOf)).toISOString().slice(0,10);if(!parseDay(day))throw new Error("asOf must contain an ISO date");
 const metrics=[...input.openingBalances,...input.entries.map(e=>e.amount)];
 const passport=buildEvidencePassport({id:"cashflow:"+input.asOf,generatedAt:input.generatedAt,asOf:input.asOf,evidenceRecords:input.evidenceRecords,metrics});
 const duplicates=new Set<string>(),metricCounts=new Map<string,number>();
 for(const m of passport.metrics)metricCounts.set(m.id,(metricCounts.get(m.id)??0)+1);
 for(const [id,count] of metricCounts)if(count>1)duplicates.add(id);
 const byId=new Map<string,MetricSnapshot>();
 for(const m of passport.metrics)if(!duplicates.has(m.id))byId.set(m.id,m);
 const openingCurrencies=new Map<string,MetricSnapshot>(),duplicateOpening=new Set<string>();
 const topWarnings:string[]=(input.openingBalanceWarnings??[]).filter(w=>typeof w==="string"&&w.trim().length>0&&w.length<=500);
 for(const raw of input.openingBalances){
  if(typeof raw.currency!=="string"||!ISO_CURRENCY.test(raw.currency)){
   topWarnings.push("OPENING_BALANCE_CURRENCY_IDENTITY_INVALID");
   continue;
  }
  if(openingCurrencies.has(raw.currency))duplicateOpening.add(raw.currency);
  else openingCurrencies.set(raw.currency,byId.get(raw.id)??{...raw,status:"UNVERIFIED",warnings:[...raw.warnings,"METRIC_ID_AMBIGUOUS_OR_MISSING"]});
 }
 const validEntries=input.entries.map(entry=>{
  const metric=byId.get(entry.amount.id),dueDate=parseDay(entry.dueDate),amountMinor=metric?decimalToMinorUnits(metric.value,2):null;
  const calculatedAtMicros=metric?strictTimestamp(metric.lineage.calculatedAt):null;
  const calculationClockValid=calculatedAtMicros!==null&&calculatedAtMicros<=generatedAtMicros;
  const valid=Boolean(metric&&calculationClockValid&&metric.status==="VERIFIED"&&metric.unit==="CURRENCY"&&
    typeof metric.currency==="string"&&ISO_CURRENCY.test(metric.currency)&&metric.currency===entry.amount.currency&&metric.asOf===input.asOf&&
    metric.completeness==="COMPLETE"&&metric.quality==="ACCEPTABLE"&&metric.lineage.evidenceIds.length&&
    amountMinor!==null&&amountMinor>=0n&&dueDate&&(entry.direction==="INFLOW"||entry.direction==="OUTFLOW")&&entry.id.trim());
  return {entry,metric,dueDate,amountMinor,calculationClockValid,valid};
 });
 const duplicateEntryIds=new Set<string>(),seen=new Set<string>();
 for(const entry of input.entries){if(seen.has(entry.id))duplicateEntryIds.add(entry.id);seen.add(entry.id)}
 const scheduleStatus=statusOf(input.scheduleStatus,input.scheduleCompleteness,input.scheduleQuality);
 const result:CashflowForecastPoint[]=[];
 // Scheduled evidence may be displayed without a cash opening balance. The currency
 // is still sourced from a validated schedule metric; no opening or projected balance
 // is synthesized when the bank/cash source is absent.
 // Keep every identifiable scheduled currency visible, even when its evidence is
 // downgraded. Hiding an unverified currency would hide a coverage gap from operators.
 const scheduledCurrencies=validEntries.flatMap(item=>{
  const currency=item.metric?.currency??item.entry.amount.currency;
  return typeof currency==="string"&&ISO_CURRENCY.test(currency)?[currency]:[];
 });
 const invalidScheduleCurrencyIdentity=input.entries.some(entry=>
  typeof entry.amount.currency!=="string"||!ISO_CURRENCY.test(entry.amount.currency));
 const currencies=new Set<string>([...openingCurrencies.keys(),...scheduledCurrencies]);
 for(const currency of [...currencies].sort()){
  const opening=openingCurrencies.get(currency);
  const openingCalculatedAtMicros=opening?strictTimestamp(opening.lineage.calculatedAt):null;
  const openingCalculationClockValid=openingCalculatedAtMicros!==null&&openingCalculatedAtMicros<=generatedAtMicros;
  const openingMinor=opening?decimalToMinorUnits(opening.value,2,true):null;
  const openingValue=openingMinor===null?null:minorUnitsToNumber(openingMinor,2);
  const openingValid=Boolean(opening&&!duplicateOpening.has(currency)&&opening.status==="VERIFIED"&&opening.unit==="CURRENCY"&&opening.currency===currency&&
   opening.asOf===input.asOf&&openingCalculationClockValid&&opening.completeness==="COMPLETE"&&opening.quality==="ACCEPTABLE"&&opening.lineage.evidenceIds.length>0&&openingMinor!==null&&openingValue!==null);
  const scoped=validEntries.filter(x=>(x.metric?.currency??x.entry.amount.currency)===currency);
  const badScoped=validEntries.some(x=>x.entry.amount.currency===currency&&!x.valid);
  const duplicateScoped=input.entries.some(e=>duplicateEntryIds.has(e.id)&&e.amount.currency===currency);
  const dateCoverageValid=!input.entries.some(e=>!parseDay(e.dueDate)&&(!e.amount.currency||e.amount.currency===currency));
  const hasUnclassifiedCurrency=input.entries.some(e=>!e.amount.currency?.trim());
  const complete=scheduleStatus==="VERIFIED"&&!badScoped&&!duplicateScoped&&dateCoverageValid&&
   !hasUnclassifiedCurrency&&!invalidScheduleCurrencyIdentity;
  const baseWarnings=[
   ...(openingValid?[]:["OPENING_BALANCE_NOT_VERIFIED"]),
   ...(opening&&!openingCalculationClockValid?["OPENING_BALANCE_CALCULATION_CLOCK_INVALID"]:[]),
   ...(scoped.some(x=>x.metric&&!x.calculationClockValid)?["SCHEDULE_METRIC_CALCULATION_CLOCK_INVALID"]:[]),
   ...(scheduleStatus==="VERIFIED"?[]:["SCHEDULE_SOURCE_NOT_COMPLETE_OR_VERIFIED"]),
   ...(badScoped?["SCHEDULE_ENTRY_NOT_VERIFIED"]:[]),
   ...(duplicateScoped?["DUPLICATE_SCHEDULE_ENTRY_ID"]:[]),
   ...(!dateCoverageValid?["INVALID_DUE_DATE"]:[]),
   ...(hasUnclassifiedCurrency?["UNSCOPED_SCHEDULE_CURRENCY"]:[]),
   ...(invalidScheduleCurrencyIdentity?["INVALID_SCHEDULE_CURRENCY_IDENTITY"]:[]),
  ];
  for(const horizon of [7,30,90] as const){
   const end=addDays(day,horizon),window=scoped.filter(x=>x.dueDate!==null&&x.dueDate>=day&&x.dueDate<end);
   const knownInflowMinor=window.filter(x=>x.valid&&x.entry.direction==="INFLOW").reduce((sum,x)=>sum+(x.amountMinor??0n),0n);
   const knownOutflowMinor=window.filter(x=>x.valid&&x.entry.direction==="OUTFLOW").reduce((sum,x)=>sum+(x.amountMinor??0n),0n);
   const knownInflow=minorUnitsToNumber(knownInflowMinor,2);
   const knownOutflow=minorUnitsToNumber(knownOutflowMinor,2);
   const aggregatesSafe=knownInflow!==null&&knownOutflow!==null;
   const hasKnownInflows=window.some(x=>x.valid&&x.entry.direction==="INFLOW");
   const hasKnownOutflows=window.some(x=>x.valid&&x.entry.direction==="OUTFLOW");
   // The merged schedule is complete only after receivables, supplier payables and approved
   // operating-expense commitments have all passed source/evidence checks.
   const projectedMinor=complete&&openingValid&&aggregatesSafe
    ?(openingMinor as bigint)+knownInflowMinor-knownOutflowMinor:null;
   const projected=projectedMinor===null?null:minorUnitsToNumber(projectedMinor,2);
   const closingScheduleComplete=complete&&aggregatesSafe&&(!openingValid||projected!==null);
   const status=resolveCashflowPointStatus(opening,openingValid,closingScheduleComplete,scheduleStatus);
   const sources=[...(opening?[opening]:[]),...window.flatMap(x=>x.metric?[x.metric]:[])];
   const evidenceIds=[...new Set(sources.flatMap(m=>m.lineage.evidenceIds))];
   const formulaVersions=[...new Set(sources.map(m=>m.lineage.formulaId+"@"+m.lineage.formulaVersion))];
   result.push({
    currency,horizonDays:horizon,period:{from:day,to:end},asOf:input.asOf,openingBalance:openingValid?openingValue:null,
    knownInflows:complete||hasKnownInflows?knownInflow:null,knownOutflows:complete||hasKnownOutflows?knownOutflow:null,
    projectedBalance:projected,status,scheduleComplete:closingScheduleComplete,formulaId:FORMULA_ID,formulaVersion:FORMULA_VERSION,
    evidenceIds,formulaVersions,warnings:[...baseWarnings,...(!aggregatesSafe?["SCHEDULE_AMOUNT_OUT_OF_RANGE"]:[]),...(!closingScheduleComplete?["OUTFLOW_SCHEDULE_NOT_VERIFIED_OR_UNAVAILABLE"]:[]),...(projectedMinor!==null&&projected===null?["PROJECTED_BALANCE_OUT_OF_RANGE"]:[]),...(projected===null?["PROJECTED_BALANCE_WITHHELD"]:[])],
   });
  }
 }
 for(const item of validEntries)if(!item.metric?.currency||!openingCurrencies.has(item.metric.currency))topWarnings.push("SCHEDULE_CURRENCY_WITHOUT_OPENING_BALANCE:"+String(item.metric?.currency??"UNKNOWN"));
 return {id:input.id,generatedAt:input.generatedAt,asOf:input.asOf,points:result,warnings:[...new Set(topWarnings)]};
}