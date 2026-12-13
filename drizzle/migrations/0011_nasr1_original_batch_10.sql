-- SOURCE: 20261106090000_operational_task_quality_reviews.sql
CREATE TABLE IF NOT EXISTS public.operational_task_quality_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  task_id uuid NOT NULL REFERENCES public.ai_tasks(id) ON DELETE RESTRICT,
  decision_outcome_id uuid REFERENCES public.decision_outcomes(id) ON DELETE RESTRICT,
  review_type text NOT NULL CHECK (review_type IN ('ACTIONABILITY','RECOMMENDATION_DISPOSITION','ALERT_VALIDATION')),
  actionability text CHECK (actionability IN ('ACTIONABLE','NOT_ACTIONABLE','DEFERRED')),
  disposition text CHECK (disposition IN ('APPROVED','REJECTED','DEFERRED')),
  alert_verdict text CHECK (alert_verdict IN ('TRUE_POSITIVE','FALSE_POSITIVE','NEEDS_REVIEW')),
  reason_code text CHECK (reason_code IN (
    'SOURCE_MISSING','SOURCE_INCOMPLETE','SOURCE_STALE','SOURCE_MISMATCH',
    'ALREADY_RESOLVED','DUPLICATE_RECOMMENDATION','OUT_OF_SCOPE','POLICY_CONFLICT',
    'RESOURCE_UNAVAILABLE','TIMING_NOT_APPROPRIATE','LOW_EXPECTED_IMPACT',
    'BUDGET_CONSTRAINT','THRESHOLD_NOT_MET','OTHER'
  )),
  reason_note text CHECK (reason_note IS NULL OR char_length(reason_note)<=500),
  cause_key text,
  task_updated_at timestamptz NOT NULL,
  task_status_snapshot text NOT NULL,
  task_role_snapshot text NOT NULL,
  task_type_snapshot text NOT NULL,
  actor_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  actor_role text NOT NULL CHECK (actor_role IN ('admin','manager')),
  event_id text NOT NULL CHECK (char_length(btrim(event_id)) BETWEEN 1 AND 100),
  idempotency_key text NOT NULL CHECK (char_length(btrim(idempotency_key)) BETWEEN 1 AND 100),
  command_payload jsonb NOT NULL CHECK (jsonb_typeof(command_payload)='object'),
  result_snapshot jsonb NOT NULL CHECK (jsonb_typeof(result_snapshot)='object'),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT operational_task_quality_event_shape_check CHECK (
    (review_type='ACTIONABILITY'
      AND actionability IS NOT NULL AND disposition IS NULL AND alert_verdict IS NULL
      AND ((actionability='ACTIONABLE' AND reason_code IS NULL AND reason_note IS NULL)
        OR (actionability IN ('NOT_ACTIONABLE','DEFERRED') AND reason_code IS NOT NULL)))
    OR
    (review_type='RECOMMENDATION_DISPOSITION'
      AND actionability IS NULL AND disposition IS NOT NULL AND alert_verdict IS NULL
      AND ((disposition='APPROVED' AND reason_code IS NULL AND reason_note IS NULL)
        OR (disposition IN ('REJECTED','DEFERRED') AND reason_code IS NOT NULL)))
    OR
    (review_type='ALERT_VALIDATION'
      AND actionability IS NULL AND disposition IS NULL AND alert_verdict IS NOT NULL
      AND ((alert_verdict IN ('TRUE_POSITIVE','NEEDS_REVIEW') AND reason_code IS NULL AND reason_note IS NULL)
        OR (alert_verdict='FALSE_POSITIVE' AND reason_code IS NOT NULL)))
  ),
  CONSTRAINT operational_task_quality_other_reason_check CHECK (
    (reason_code='OTHER' AND reason_note IS NOT NULL AND char_length(btrim(reason_note))>0)
    OR (reason_code IS DISTINCT FROM 'OTHER' AND reason_note IS NULL)
  ),
  UNIQUE (organization_id,event_id),
  UNIQUE (organization_id,idempotency_key)
);
GRANT ALL ON TABLE public."operational_task_quality_events" TO service_role;
CREATE INDEX IF NOT EXISTS operational_task_quality_task_history_idx
  ON public.operational_task_quality_events(organization_id,task_id,review_type,created_at DESC,id DESC);
CREATE INDEX IF NOT EXISTS operational_task_quality_outcome_history_idx
  ON public.operational_task_quality_events(organization_id,decision_outcome_id,review_type,created_at DESC)
  WHERE decision_outcome_id IS NOT NULL;
ALTER TABLE public.operational_task_quality_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.operational_task_quality_events FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.prevent_operational_task_quality_event_mutation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='operational task quality review history is append-only';
END;
$function$;
REVOKE ALL ON FUNCTION public.prevent_operational_task_quality_event_mutation() FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS operational_task_quality_events_append_only ON public.operational_task_quality_events;
CREATE TRIGGER operational_task_quality_events_append_only
BEFORE UPDATE OR DELETE ON public.operational_task_quality_events
FOR EACH ROW EXECUTE FUNCTION public.prevent_operational_task_quality_event_mutation();
CREATE OR REPLACE FUNCTION public.record_operational_task_quality_review(
  p_task_id uuid,
  p_expected_task_updated_at timestamptz,
  p_review_type text,
  p_review jsonb,
  p_event_id text,
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_role text;
  v_task public.ai_tasks%ROWTYPE;
  v_decision_outcome_id uuid;
  v_actionability text;
  v_disposition text;
  v_alert_verdict text;
  v_reason_code text;
  v_reason_note text;
  v_allowed_reason boolean:=false;
  v_payload jsonb;
  v_existing_actor uuid;
  v_existing_payload jsonb;
  v_existing_result jsonb;
  v_event uuid;
  v_event_snapshot jsonb;
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='administrator or manager permission required to review task quality';
  END IF;

  SELECT r.role INTO v_role
  FROM public.profiles p
  JOIN public.user_roles r ON r.profile_id=p.id
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
    AND p.organization_id=v_org AND p.is_active
    AND r.role IN ('admin','manager')
  ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END
  LIMIT 1
  FOR SHARE OF p,r;

  IF v_role IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active same-organization manager profile required';
  END IF;
  IF p_task_id IS NULL OR p_expected_task_updated_at IS NULL
     OR p_review_type IS NULL
     OR p_review_type NOT IN ('ACTIONABILITY','RECOMMENDATION_DISPOSITION','ALERT_VALIDATION')
     OR p_review IS NULL OR pg_catalog.jsonb_typeof(p_review) IS DISTINCT FROM 'object'
     OR p_event_id IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_event_id)) NOT BETWEEN 1 AND 100
     OR p_idempotency_key IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_idempotency_key)) NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid task quality review envelope';
  END IF;
  IF EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_object_keys(p_review) k(key)
    WHERE k.key NOT IN ('actionability','disposition','alertVerdict','reasonCode','reasonNote','decisionOutcomeId')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='task quality review contains unsupported fields';
  END IF;

  v_actionability:=p_review->>'actionability';
  v_disposition:=p_review->>'disposition';
  v_alert_verdict:=p_review->>'alertVerdict';
  v_reason_code:=p_review->>'reasonCode';
  v_reason_note:=nullif(pg_catalog.btrim(coalesce(p_review->>'reasonNote','')),'');
  IF v_reason_note IS NOT NULL AND pg_catalog.char_length(v_reason_note)>500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='task quality review note exceeds 500 characters';
  END IF;

  IF p_review ? 'decisionOutcomeId' THEN
    IF pg_catalog.jsonb_typeof(p_review->'decisionOutcomeId') IS DISTINCT FROM 'string' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='decision outcome reference must be a UUID string';
    END IF;
    BEGIN
      v_decision_outcome_id:=(p_review->>'decisionOutcomeId')::uuid;
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='decision outcome reference is invalid';
    END;
  END IF;

  IF v_reason_code IS NOT NULL AND v_reason_code NOT IN (
    'SOURCE_MISSING','SOURCE_INCOMPLETE','SOURCE_STALE','SOURCE_MISMATCH',
    'ALREADY_RESOLVED','DUPLICATE_RECOMMENDATION','OUT_OF_SCOPE','POLICY_CONFLICT',
    'RESOURCE_UNAVAILABLE','TIMING_NOT_APPROPRIATE','LOW_EXPECTED_IMPACT',
    'BUDGET_CONSTRAINT','THRESHOLD_NOT_MET','OTHER'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='unsupported task quality reason code';
  END IF;

  IF p_review_type='ACTIONABILITY' THEN
    IF v_actionability IS NULL OR v_actionability NOT IN ('ACTIONABLE','NOT_ACTIONABLE','DEFERRED')
       OR p_review ? 'disposition' OR p_review ? 'alertVerdict' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='actionability review shape is invalid';
    END IF;
    IF v_actionability IN ('NOT_ACTIONABLE','DEFERRED') AND v_reason_code IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='non-actionable or deferred task requires a reason';
    END IF;
    IF v_actionability='ACTIONABLE' AND (v_reason_code IS NOT NULL OR v_reason_note IS NOT NULL) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='actionable review cannot carry a rejection reason';
    END IF;
    v_allowed_reason:=v_reason_code IS NULL OR v_reason_code IN (
      'SOURCE_MISSING','SOURCE_INCOMPLETE','SOURCE_STALE','SOURCE_MISMATCH',
      'ALREADY_RESOLVED','DUPLICATE_RECOMMENDATION','OUT_OF_SCOPE','POLICY_CONFLICT',
      'RESOURCE_UNAVAILABLE','TIMING_NOT_APPROPRIATE','LOW_EXPECTED_IMPACT',
      'BUDGET_CONSTRAINT','OTHER'
    );
  ELSIF p_review_type='RECOMMENDATION_DISPOSITION' THEN
    IF v_disposition IS NULL OR v_disposition NOT IN ('APPROVED','REJECTED','DEFERRED')
       OR p_review ? 'actionability' OR p_review ? 'alertVerdict' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='recommendation disposition shape is invalid';
    END IF;
    IF v_disposition IN ('REJECTED','DEFERRED') AND v_reason_code IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='rejected or deferred recommendation requires a reason';
    END IF;
    IF v_disposition='APPROVED' AND (v_reason_code IS NOT NULL OR v_reason_note IS NOT NULL) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='approved recommendation cannot carry a rejection reason';
    END IF;
    v_allowed_reason:=v_reason_code IS NULL OR v_reason_code IN (
      'SOURCE_MISSING','SOURCE_INCOMPLETE','SOURCE_STALE','SOURCE_MISMATCH',
      'ALREADY_RESOLVED','DUPLICATE_RECOMMENDATION','OUT_OF_SCOPE','POLICY_CONFLICT',
      'RESOURCE_UNAVAILABLE','TIMING_NOT_APPROPRIATE','LOW_EXPECTED_IMPACT',
      'BUDGET_CONSTRAINT','OTHER'
    );
  ELSE
    IF v_alert_verdict IS NULL OR v_alert_verdict NOT IN ('TRUE_POSITIVE','FALSE_POSITIVE','NEEDS_REVIEW')
       OR p_review ? 'actionability' OR p_review ? 'disposition' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='alert validation shape is invalid';
    END IF;
    IF v_alert_verdict='FALSE_POSITIVE' AND v_reason_code IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='false-positive alert requires a reason';
    END IF;
    IF v_alert_verdict IN ('TRUE_POSITIVE','NEEDS_REVIEW') AND (v_reason_code IS NOT NULL OR v_reason_note IS NOT NULL) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only a false-positive alert may carry a false-alarm reason';
    END IF;
    v_allowed_reason:=v_reason_code IS NULL OR v_reason_code IN (
      'SOURCE_STALE','SOURCE_MISMATCH','ALREADY_RESOLVED',
      'DUPLICATE_RECOMMENDATION','THRESHOLD_NOT_MET','OTHER'
    );
  END IF;

  IF NOT v_allowed_reason THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reason code is not valid for this review type';
  END IF;
  IF v_reason_code='OTHER' AND v_reason_note IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='OTHER reason requires a brief explanation';
  END IF;
  IF v_reason_code IS DISTINCT FROM 'OTHER' AND v_reason_note IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reason note is accepted only for OTHER';
  END IF;

  v_payload:=pg_catalog.jsonb_build_object(
    'taskId',p_task_id::text,
    'expectedTaskUpdatedAt',p_expected_task_updated_at,
    'reviewType',p_review_type,
    'review',p_review
  );
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':task-quality:'||p_idempotency_key,0)
  );

  SELECT e.actor_profile_id,e.command_payload,e.result_snapshot
  INTO v_existing_actor,v_existing_payload,v_existing_result
  FROM public.operational_task_quality_events e
  WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key;
  IF FOUND THEN
    IF v_existing_actor<>v_actor OR v_existing_payload IS DISTINCT FROM v_payload THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='task quality idempotency payload conflict';
    END IF;
    RETURN v_existing_result||pg_catalog.jsonb_build_object('duplicate',true);
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.operational_task_quality_events e
    WHERE e.organization_id=v_org AND e.event_id=p_event_id
  ) THEN
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='task quality event id already exists';
  END IF;

  SELECT t.* INTO v_task
  FROM public.ai_tasks t
  WHERE t.id=p_task_id AND t.organization_id=v_org
  FOR UPDATE;
  IF NOT FOUND OR NOT public.can_view_operational_task_role(v_task.task_role) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='task is unavailable for this organization or role';
  END IF;
  IF v_task.updated_at IS DISTINCT FROM p_expected_task_updated_at THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='task changed after the review was opened; reload before recording';
  END IF;

  IF v_decision_outcome_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.decision_outcomes o
    WHERE o.id=v_decision_outcome_id AND o.organization_id=v_org
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='decision outcome is unavailable for this organization';
  END IF;

  v_event:=gen_random_uuid();
  v_event_snapshot:=pg_catalog.jsonb_build_object(
    'id',v_event,'eventId',pg_catalog.btrim(p_event_id),'taskId',p_task_id,
    'decisionOutcomeId',v_decision_outcome_id,'reviewType',p_review_type,
    'actionability',v_actionability,'disposition',v_disposition,
    'alertVerdict',v_alert_verdict,'reasonCode',v_reason_code,'createdAt',pg_catalog.clock_timestamp()
  );
  v_result:=pg_catalog.jsonb_build_object('ok',true,'duplicate',false,'event',v_event_snapshot);

  INSERT INTO public.operational_task_quality_events(
    id,organization_id,task_id,decision_outcome_id,review_type,actionability,disposition,alert_verdict,
    reason_code,reason_note,cause_key,task_updated_at,task_status_snapshot,task_role_snapshot,
    task_type_snapshot,actor_profile_id,actor_role,event_id,idempotency_key,command_payload,result_snapshot
  ) VALUES (
    v_event,v_org,p_task_id,v_decision_outcome_id,p_review_type,v_actionability,v_disposition,v_alert_verdict,
    v_reason_code,v_reason_note,v_reason_code,v_task.updated_at,v_task.status,v_task.task_role,
    coalesce(nullif(v_task.task_type,''),'UNCLASSIFIED'),v_actor,v_role,
    pg_catalog.btrim(p_event_id),pg_catalog.btrim(p_idempotency_key),v_payload,v_result
  );

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  ) VALUES (
    v_org,v_actor,'operational_task.quality_reviewed','ai_task',p_task_id,NULL,
    pg_catalog.jsonb_build_object(
      'eventId',pg_catalog.btrim(p_event_id),
      'decisionOutcomeId',v_decision_outcome_id,
      'reviewType',p_review_type,
      'actionability',v_actionability,
      'disposition',v_disposition,
      'alertVerdict',v_alert_verdict,
      'reasonCode',v_reason_code
    )
  );

  RETURN v_result;
END;
$function$;
CREATE OR REPLACE FUNCTION public.fetch_operational_task_quality_metrics()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.operational_tasks_can_manage() THEN
    RETURN pg_catalog.jsonb_build_object(
      'status','RESTRICTED',
      'reasonCode','QUALITY_REVIEW_MANAGER_ONLY'
    );
  END IF;

  WITH visible_tasks AS MATERIALIZED (
    SELECT t.id
    FROM public.ai_tasks t
    WHERE t.organization_id=v_org
      AND public.can_view_operational_task_role(t.task_role)
  ),
  ranked AS MATERIALIZED (
    SELECT e.*,
      coalesce(e.decision_outcome_id::text,'task:'||e.task_id::text) AS review_subject,
      pg_catalog.row_number() OVER (
        PARTITION BY e.review_type,e.task_id,e.decision_outcome_id
        ORDER BY e.created_at DESC,e.id DESC
      ) AS review_rank
    FROM public.operational_task_quality_events e
    JOIN visible_tasks t ON t.id=e.task_id
    WHERE e.organization_id=v_org
  ),
  latest AS MATERIALIZED (
    SELECT * FROM ranked WHERE review_rank=1
  ),
  action_counts AS (
    SELECT
      count(*) AS reviewed_count,
      count(*) FILTER (WHERE actionability='ACTIONABLE') AS actionable_count,
      count(*) FILTER (WHERE actionability='NOT_ACTIONABLE') AS not_actionable_count,
      count(*) FILTER (WHERE actionability='DEFERRED') AS deferred_count
    FROM latest WHERE review_type='ACTIONABILITY'
  ),
  disposition_counts AS (
    SELECT
      count(*) AS reviewed_count,
      count(*) FILTER (WHERE disposition='APPROVED') AS approved_count,
      count(*) FILTER (WHERE disposition='REJECTED') AS rejected_count,
      count(*) FILTER (WHERE disposition='DEFERRED') AS deferred_count
    FROM latest WHERE review_type='RECOMMENDATION_DISPOSITION'
  ),
  alert_counts AS (
    SELECT
      count(*) AS reviewed_count,
      count(*) FILTER (WHERE alert_verdict='TRUE_POSITIVE') AS true_positive_count,
      count(*) FILTER (WHERE alert_verdict='FALSE_POSITIVE') AS false_positive_count,
      count(*) FILTER (WHERE alert_verdict='NEEDS_REVIEW') AS needs_review_count
    FROM latest WHERE review_type='ALERT_VALIDATION'
  ),
  cause_counts AS (
    SELECT reason_code,count(DISTINCT task_id) AS task_count,count(*) AS event_count
    FROM latest
    WHERE reason_code IS NOT NULL
      AND (
        (review_type='ACTIONABILITY' AND actionability IN ('NOT_ACTIONABLE','DEFERRED'))
        OR (review_type='RECOMMENDATION_DISPOSITION' AND disposition IN ('REJECTED','DEFERRED'))
        OR (review_type='ALERT_VALIDATION' AND alert_verdict='FALSE_POSITIVE')
      )
    GROUP BY reason_code
    HAVING count(DISTINCT task_id)>1
  ),
  rejection_reasons AS (
    SELECT reason_code,count(*) AS review_count,count(DISTINCT task_id) AS task_count
    FROM latest
    WHERE review_type='RECOMMENDATION_DISPOSITION' AND disposition='REJECTED' AND reason_code IS NOT NULL
    GROUP BY reason_code
  ),
  deferral_reasons AS (
    SELECT reason_code,count(*) AS review_count,count(DISTINCT task_id) AS task_count
    FROM latest
    WHERE (
      (review_type='RECOMMENDATION_DISPOSITION' AND disposition='DEFERRED')
      OR (review_type='ACTIONABILITY' AND actionability='DEFERRED')
    ) AND reason_code IS NOT NULL
    GROUP BY reason_code
  ),
  non_actionable_reasons AS (
    SELECT reason_code,count(*) AS review_count,count(DISTINCT task_id) AS task_count
    FROM latest
    WHERE review_type='ACTIONABILITY' AND actionability='NOT_ACTIONABLE' AND reason_code IS NOT NULL
    GROUP BY reason_code
  )
  SELECT pg_catalog.jsonb_build_object(
    'status',CASE WHEN (SELECT count(*) FROM latest)=0 THEN 'EMPTY' ELSE 'READY' END,
    'scope',pg_catalog.jsonb_build_object(
      'visibleTaskCount',(SELECT count(*) FROM visible_tasks),
      'reviewedTaskCount',(SELECT count(DISTINCT task_id) FROM latest)
    ),
    'actionability',(
      SELECT pg_catalog.jsonb_build_object(
        'reviewedCount',a.reviewed_count,
        'actionableCount',a.actionable_count,
        'notActionableCount',a.not_actionable_count,
        'deferredCount',a.deferred_count,
        'rateDenominator',a.actionable_count+a.not_actionable_count,
        'actionableRatePercent',CASE WHEN a.actionable_count+a.not_actionable_count>0
          THEN pg_catalog.round(a.actionable_count*100.0/(a.actionable_count+a.not_actionable_count),2) ELSE NULL END,
        'notActionableReasons',coalesce((
          SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
            'reasonCode',r.reason_code,'reviewCount',r.review_count,'affectedTaskCount',r.task_count
          ) ORDER BY r.review_count DESC,r.reason_code)
          FROM non_actionable_reasons r
        ),'[]'::jsonb)
      ) FROM action_counts a
    ),
    'disposition',(
      SELECT pg_catalog.jsonb_build_object(
        'reviewedCount',d.reviewed_count,
        'approvedCount',d.approved_count,
        'rejectedCount',d.rejected_count,
        'deferredCount',d.deferred_count,
        'rejectionReasons',coalesce((
          SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
            'reasonCode',r.reason_code,'reviewCount',r.review_count,'affectedTaskCount',r.task_count
          ) ORDER BY r.review_count DESC,r.reason_code)
          FROM rejection_reasons r
        ),'[]'::jsonb),
        'deferralReasons',coalesce((
          SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
            'reasonCode',r.reason_code,'reviewCount',r.review_count,'affectedTaskCount',r.task_count
          ) ORDER BY r.review_count DESC,r.reason_code)
          FROM deferral_reasons r
        ),'[]'::jsonb)
      ) FROM disposition_counts d
    ),
    'alerts',(
      SELECT pg_catalog.jsonb_build_object(
        'reviewedCount',a.reviewed_count,
        'truePositiveCount',a.true_positive_count,
        'falsePositiveCount',a.false_positive_count,
        'needsReviewCount',a.needs_review_count,
        'falseAlarmDenominator',a.true_positive_count+a.false_positive_count,
        'falseAlarmRatePercent',CASE WHEN a.true_positive_count+a.false_positive_count>0
          THEN pg_catalog.round(a.false_positive_count*100.0/(a.true_positive_count+a.false_positive_count),2) ELSE NULL END
      ) FROM alert_counts a
    ),
    'causeReviewCount',(
      SELECT count(*) FROM latest
      WHERE reason_code IS NOT NULL
        AND (
          (review_type='ACTIONABILITY' AND actionability IN ('NOT_ACTIONABLE','DEFERRED'))
          OR (review_type='RECOMMENDATION_DISPOSITION' AND disposition IN ('REJECTED','DEFERRED'))
          OR (review_type='ALERT_VALIDATION' AND alert_verdict='FALSE_POSITIVE')
        )
    ),
    'repeatedCauses',coalesce((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'reasonCode',c.reason_code,'affectedTaskCount',c.task_count,'reviewCount',c.event_count
      ) ORDER BY c.task_count DESC,c.reason_code)
      FROM cause_counts c
    ),'[]'::jsonb)
  )
  INTO v_result;

  RETURN v_result;
END;
$function$;
CREATE OR REPLACE FUNCTION public.fetch_task_performance_scorecard_with_quality()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_scorecard jsonb;
  v_quality jsonb;
  v_unavailable jsonb;
BEGIN
  v_scorecard:=public.fetch_task_performance_scorecard();
  v_quality:=public.fetch_operational_task_quality_metrics();

  -- Remove only the metric labels that now have a reviewed population and a valid denominator.
  -- Never turn an unreviewed population or a NULL denominator into a numeric zero.
  SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.to_jsonb(metric) ORDER BY ordinality),'[]'::jsonb)
    INTO v_unavailable
    FROM pg_catalog.jsonb_array_elements_text(v_scorecard->'unavailableMetrics') WITH ORDINALITY AS items(metric,ordinality)
   WHERE NOT (
     v_quality->>'status'='READY'
     AND (
       (metric='ACTIONABILITY_RATE' AND pg_catalog.jsonb_typeof(v_quality->'actionability'->'actionableRatePercent')='number')
       OR (metric='FALSE_ALARM_RATE' AND pg_catalog.jsonb_typeof(v_quality->'alerts'->'falseAlarmRatePercent')='number')
       OR (metric='REPEATED_CAUSE_RATE' AND coalesce((v_quality->>'causeReviewCount')::numeric,0)>0)
     )
   );

  RETURN pg_catalog.jsonb_set(
    v_scorecard||pg_catalog.jsonb_build_object('quality',v_quality),
    '{unavailableMetrics}',
    v_unavailable,
    true
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.record_operational_task_quality_review(uuid,timestamptz,text,jsonb,text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.fetch_operational_task_quality_metrics() FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.fetch_task_performance_scorecard_with_quality() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_operational_task_quality_review(uuid,timestamptz,text,jsonb,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.fetch_operational_task_quality_metrics() TO authenticated;
GRANT EXECUTE ON FUNCTION public.fetch_task_performance_scorecard_with_quality() TO authenticated;
COMMENT ON TABLE public.operational_task_quality_events IS
  'Append-only, manager-reviewed task actionability, recommendation disposition and false-alarm evidence. Direct client table access is revoked; only tenant-derived validated RPCs can append or aggregate.';
COMMENT ON FUNCTION public.record_operational_task_quality_review(uuid,timestamptz,text,jsonb,text,text) IS
  'Records one idempotent manager review for a same-tenant task and optional same-tenant decision outcome, bound to the task updated_at observed by the reviewer. Does not mutate the task or decision state.';
COMMENT ON FUNCTION public.fetch_operational_task_quality_metrics() IS
  'Aggregates latest append-only manager review per task/decision and review type; denominators exclude deferred and needs-review observations.';
COMMENT ON FUNCTION public.fetch_task_performance_scorecard_with_quality() IS
  'Returns the standard task performance scorecard plus manager-scoped, reason-coded quality review metrics.';

-- SOURCE: 20261106100000_customer_service_intelligence_summary.sql
CREATE OR REPLACE FUNCTION public.get_customer_service_work_queue_summary()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_as_of timestamptz := pg_catalog.now();
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff()
     OR NOT EXISTS (
       SELECT 1
         FROM public.profiles p
        WHERE p.id = v_actor
          AND p.auth_user_id = auth.uid()
          AND p.organization_id = v_org
          AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active same-organization staff permission is required to read customer service intelligence';
  END IF;

  WITH active_cases AS (
    SELECT
      cs.id,
      cs.status,
      cs.priority,
      cs.first_response_at,
      cs.response_due_at,
      cs.resolution_due_at,
      task.assigned_to
    FROM public.customer_service_cases cs
    LEFT JOIN LATERAL (
      SELECT t.assigned_to
        FROM public.ai_tasks t
       WHERE t.organization_id = v_org
         AND t.source_event_key = 'customer-service-case:' || cs.id::text
       ORDER BY t.created_at DESC, t.id DESC
       LIMIT 1
    ) task ON true
    WHERE cs.organization_id = v_org
      AND cs.status NOT IN ('resolved', 'closed')
  )
  SELECT pg_catalog.jsonb_build_object(
    'as_of', v_as_of,
    'scope', 'ALL_ACTIVE_CASES_IN_CURRENT_ORGANIZATION',
    'complete_population', true,
    'summary', pg_catalog.jsonb_build_object(
      'open_count', count(*),
      'response_overdue_count', count(*) FILTER (
        WHERE first_response_at IS NULL AND response_due_at < v_as_of
      ),
      'resolution_overdue_count', count(*) FILTER (
        WHERE resolution_due_at < v_as_of
      ),
      'unassigned_count', count(*) FILTER (
        WHERE assigned_to IS NULL
      ),
      'urgent_count', count(*) FILTER (
        WHERE priority = 'urgent'
      ),
      'high_count', count(*) FILTER (
        WHERE priority = 'high'
      )
    )
  )
    INTO v_result
    FROM active_cases;

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_customer_service_work_queue_summary() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_service_work_queue_summary() TO authenticated;
COMMENT ON FUNCTION public.get_customer_service_work_queue_summary() IS
  'Aggregate-only, complete, current-organization active customer-service case metrics. Uses one server as-of timestamp for SLA overdue counts. Returns no case, customer, subject, description, employee or financial details. Requires an active same-organization staff profile.';

-- SOURCE: 20261106101500_purchase_receipt_batch_expiry_traceability.sql
ALTER TABLE public.purchase_receipt_items
  ADD COLUMN IF NOT EXISTS batch_number text,
  ADD COLUMN IF NOT EXISTS expiry_date date;
ALTER TABLE public.purchase_receipt_items
  ADD CONSTRAINT purchase_receipt_items_batch_number_shape
    CHECK (batch_number IS NULL OR (batch_number=pg_catalog.btrim(batch_number) AND pg_catalog.char_length(batch_number) BETWEEN 1 AND 100)),
  ADD CONSTRAINT purchase_receipt_items_expiry_requires_batch
    CHECK (expiry_date IS NULL OR batch_number IS NOT NULL);
CREATE INDEX IF NOT EXISTS purchase_receipt_items_expiry_trace_idx
  ON public.purchase_receipt_items(organization_id,expiry_date)
  WHERE expiry_date IS NOT NULL;
CREATE OR REPLACE FUNCTION public.receive_purchase_order(
  p_purchase_order_id uuid,p_lines jsonb,p_notes text,p_idempotency_key text
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid; v_po public.purchase_orders%ROWTYPE;
  v_line jsonb; v_item public.purchase_order_items%ROWTYPE;
  v_item_id uuid; v_qty numeric(15,3); v_seen uuid[]:=ARRAY[]::uuid[];
  v_receipt_id uuid; v_receipt_number text; v_existing public.purchase_receipts%ROWTYPE;
  v_fingerprint text; v_total numeric(15,2):=0; v_line_total numeric(15,2); v_costs_complete boolean:=true;
  v_balance public.inventory_balances%ROWTYPE; v_new_available numeric(15,3);
  v_batch_number text; v_expiry_raw text; v_expiry_date date;
  v_batch_lines integer:=0; v_expiry_lines integer:=0;
BEGIN
  IF auth.uid() IS NULL OR NOT public.purchase_orders_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager role required to receive purchase orders';
  END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  SELECT po.* INTO v_po FROM public.purchase_orders po WHERE po.id=p_purchase_order_id AND po.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='purchase order is not available in this organization'; END IF;
  IF p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9_-]{16,128}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid receipt idempotency key';
  END IF;
  IF p_notes IS NOT NULL AND pg_catalog.char_length(p_notes)>2000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='receipt notes exceed 2000 characters';
  END IF;
  IF p_lines IS NULL OR pg_catalog.jsonb_typeof(p_lines)<>'array'
     OR pg_catalog.jsonb_array_length(p_lines)<1 OR pg_catalog.jsonb_array_length(p_lines)>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='receipt must contain between 1 and 100 item quantities';
  END IF;
  v_fingerprint:=pg_catalog.md5(v_po.id::text||'|'||COALESCE(p_notes,'')||'|'||p_lines::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':purchase-receipt:'||p_idempotency_key,0));
  SELECT r.* INTO v_existing FROM public.purchase_receipts r
   WHERE r.organization_id=v_org AND r.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='purchase receipt idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'purchase_order',public.purchase_order_detail(v_existing.purchase_order_id),
      'receipt',pg_catalog.jsonb_build_object('id',v_existing.id,'receipt_number',v_existing.receipt_number,'purchase_order_id',v_existing.purchase_order_id,'received_at',v_existing.received_at),
      'idempotent_replay',true
    );
  END IF;
  IF v_po.status NOT IN ('submitted','partially_received') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only submitted purchase orders with outstanding items can be received';
  END IF;
  -- Serialize stock intake to a warehouse, then lock ordered lines. This prevents concurrent
  -- receipts from racing the same available balance while preserving atomic ledger posting.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':purchase-receiving-warehouse:'||v_po.warehouse_id::text,0));

  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_lines) LOOP
    IF pg_catalog.jsonb_typeof(v_line)<>'object'
       OR pg_catalog.jsonb_typeof(v_line->'item_id')<>'string'
       OR pg_catalog.jsonb_typeof(v_line->'quantity')<>'number' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='each receipt line requires item_id and numeric quantity';
    END IF;
    v_item_id:=(v_line->>'item_id')::uuid; v_qty:=(v_line->>'quantity')::numeric;
    IF v_item_id=ANY(v_seen) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='duplicate purchase order line in one receipt'; END IF;
    v_seen:=pg_catalog.array_append(v_seen,v_item_id);
    IF v_qty<=0 OR v_qty>999999999999.999 OR pg_catalog.round(v_qty,3)<>v_qty THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='receipt quantity must be positive with at most three decimals';
    END IF;

    v_batch_number:=NULL;
    IF v_line ? 'batch_number' AND v_line->'batch_number'<>'null'::jsonb THEN
      IF pg_catalog.jsonb_typeof(v_line->'batch_number')<>'string' THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='batch number must be text or null';
      END IF;
      v_batch_number:=NULLIF(pg_catalog.btrim(v_line->>'batch_number'),'');
      IF v_batch_number IS NOT NULL AND pg_catalog.char_length(v_batch_number)>100 THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='batch number must not exceed 100 characters';
      END IF;
    END IF;

    v_expiry_raw:=NULL;
    v_expiry_date:=NULL;
    IF v_line ? 'expiry_date' AND v_line->'expiry_date'<>'null'::jsonb THEN
      IF pg_catalog.jsonb_typeof(v_line->'expiry_date')<>'string' THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='expiry date must be an ISO date or null';
      END IF;
      v_expiry_raw:=pg_catalog.btrim(v_line->>'expiry_date');
      IF v_expiry_raw<>'' THEN
        IF v_expiry_raw !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
          RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='expiry date must use YYYY-MM-DD';
        END IF;
        BEGIN
          v_expiry_date:=v_expiry_raw::date;
        EXCEPTION WHEN OTHERS THEN
          RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='expiry date must be a real calendar date';
        END;
        IF pg_catalog.to_char(v_expiry_date,'YYYY-MM-DD') IS DISTINCT FROM v_expiry_raw THEN
          RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='expiry date must be a real calendar date';
        END IF;
      END IF;
    END IF;
    IF v_expiry_date IS NOT NULL THEN
      IF v_batch_number IS NULL THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='a batch number is required when an expiry date is recorded';
      END IF;
      IF v_expiry_date<(pg_catalog.now() AT TIME ZONE 'UTC')::date THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='expired stock cannot be posted into available inventory';
      END IF;
      v_expiry_lines:=v_expiry_lines+1;
    END IF;
    IF v_batch_number IS NOT NULL THEN v_batch_lines:=v_batch_lines+1; END IF;

    SELECT poi.* INTO v_item FROM public.purchase_order_items poi
     WHERE poi.id=v_item_id AND poi.purchase_order_id=v_po.id AND poi.organization_id=v_org FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='receipt line does not belong to this purchase order'; END IF;
    IF v_item.quantity_received+v_qty>v_item.quantity_ordered THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='receipt quantity exceeds outstanding ordered quantity';
    END IF;
  END LOOP;

  INSERT INTO public.purchase_receipts(
    organization_id,purchase_order_id,receipt_number,warehouse_id,notes,idempotency_key,payload_fingerprint,received_by
  ) VALUES(
    v_org,v_po.id,'PR-'||pg_catalog.to_char(pg_catalog.now(),'YYYYMMDD')||'-'||
      pg_catalog.lpad(pg_catalog.nextval('public.purchase_receipt_number_seq'::regclass)::text,6,'0'),
    v_po.warehouse_id,NULLIF(pg_catalog.btrim(COALESCE(p_notes,'')),''),p_idempotency_key,v_fingerprint,v_actor
  ) RETURNING id,receipt_number INTO v_receipt_id,v_receipt_number;

  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_lines) LOOP
    v_item_id:=(v_line->>'item_id')::uuid; v_qty:=(v_line->>'quantity')::numeric;
    v_batch_number:=NULLIF(pg_catalog.btrim(v_line->>'batch_number'),'');
    v_expiry_date:=CASE
      WHEN v_line ? 'expiry_date' AND v_line->'expiry_date'<>'null'::jsonb AND pg_catalog.btrim(v_line->>'expiry_date')<>'' THEN (v_line->>'expiry_date')::date
      ELSE NULL
    END;
    SELECT poi.* INTO v_item FROM public.purchase_order_items poi
     WHERE poi.id=v_item_id AND poi.purchase_order_id=v_po.id AND poi.organization_id=v_org FOR UPDATE;
    UPDATE public.purchase_order_items SET quantity_received=quantity_received+v_qty
     WHERE id=v_item.id;
    v_seen:=ARRAY[]::uuid[];

    INSERT INTO public.inventory_balances(product_id,warehouse_id,quantity_on_hand,quantity_reserved,reorder_point)
    SELECT p.id,v_po.warehouse_id,0,0,COALESCE(p.min_stock,0)
      FROM public.products p WHERE p.id=v_item.product_id AND p.organization_id=v_org
    ON CONFLICT(product_id,warehouse_id) DO NOTHING;
    SELECT ib.* INTO v_balance FROM public.inventory_balances ib
     WHERE ib.product_id=v_item.product_id AND ib.warehouse_id=v_po.warehouse_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='could not initialize inventory balance for receipt'; END IF;
    UPDATE public.inventory_balances SET quantity_on_hand=quantity_on_hand+v_qty,last_movement_at=now(),updated_at=now()
     WHERE id=v_balance.id RETURNING quantity_available INTO v_new_available;

    v_item_id:=v_item.id;
    v_line_total:=CASE WHEN v_item.unit_cost IS NULL THEN NULL ELSE (v_qty*v_item.unit_cost)::numeric(15,2) END;
    IF v_line_total IS NULL THEN v_costs_complete:=false; ELSE v_total:=v_total+v_line_total; END IF;
    INSERT INTO public.purchase_receipt_items(
      organization_id,receipt_id,purchase_order_item_id,product_id,quantity_received,unit_cost,line_total,batch_number,expiry_date
    ) VALUES(v_org,v_receipt_id,v_item.id,v_item.product_id,v_qty,v_item.unit_cost,v_line_total,v_batch_number,v_expiry_date);
    INSERT INTO public.inventory_movements(
      product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by
    ) VALUES(v_item.product_id,v_po.warehouse_id,'purchase_receipt',v_qty,v_new_available,'purchase_receipt',v_receipt_id,
      COALESCE(NULLIF(pg_catalog.btrim(COALESCE(p_notes,'')),''),'استلام أمر شراء '||v_po.purchase_order_number),v_actor);
  END LOOP;

  UPDATE public.purchase_receipts SET received_cost=CASE WHEN v_costs_complete THEN v_total ELSE NULL END WHERE id=v_receipt_id;
  UPDATE public.purchase_orders po SET
    status=CASE WHEN NOT EXISTS(
      SELECT 1 FROM public.purchase_order_items poi WHERE poi.purchase_order_id=po.id AND poi.quantity_received<poi.quantity_ordered
    ) THEN 'received' ELSE 'partially_received' END,
    updated_at=now()
   WHERE po.id=v_po.id;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'purchase_order.received','purchase_receipt',v_receipt_id,
    pg_catalog.jsonb_build_object('purchase_order_id',v_po.id,'prior_status',v_po.status),
    pg_catalog.jsonb_build_object('receipt_number',v_receipt_number,'purchase_order_number',v_po.purchase_order_number,
      'received_lines',pg_catalog.jsonb_array_length(p_lines),
      'batch_tracked_lines',v_batch_lines,
      'expiry_tracked_lines',v_expiry_lines,
      'received_cost',CASE WHEN v_costs_complete THEN v_total ELSE NULL END));

  RETURN pg_catalog.jsonb_build_object(
    'purchase_order',public.purchase_order_detail(v_po.id),
    'receipt',pg_catalog.jsonb_build_object('id',v_receipt_id,'receipt_number',v_receipt_number,'purchase_order_id',v_po.id,'received_at',now()),
    'idempotent_replay',false
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.fetch_purchase_order_receipt_history(
  p_purchase_order_id uuid,
  p_limit integer DEFAULT 20,
  p_offset integer DEFAULT 0
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_total integer;
  v_receipts jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id = v_profile
    AND p.auth_user_id = auth.uid()
    AND p.is_active = true;

  IF auth.uid() IS NULL OR v_profile IS NULL OR v_org IS NULL
     OR NOT public.purchase_orders_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'admin or manager role required for purchase receipt history';
  END IF;

  IF p_purchase_order_id IS NULL
     OR p_limit IS NULL OR p_limit < 1 OR p_limit > 100
     OR p_offset IS NULL OR p_offset < 0 OR p_offset > 500000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'valid purchase order and receipt history page are required';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.purchase_orders po
    WHERE po.id = p_purchase_order_id AND po.organization_id = v_org
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'purchase order is not available in this organization';
  END IF;

  SELECT count(*)::integer INTO v_total
  FROM public.purchase_receipts r
  WHERE r.organization_id = v_org
    AND r.purchase_order_id = p_purchase_order_id;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id', page.id,
        'receipt_number', page.receipt_number,
        'received_at', page.received_at,
        'item_count', page.item_count,
        'items', COALESCE((
          SELECT pg_catalog.jsonb_agg(
            pg_catalog.jsonb_build_object(
              'item_code',poi.item_code_snapshot,
              'product_name',poi.product_name_snapshot,
              'unit',poi.unit_snapshot,
              'quantity_received',ri.quantity_received::text,
              'batch_number',ri.batch_number,
              'expiry_date',CASE WHEN ri.expiry_date IS NULL THEN NULL ELSE pg_catalog.to_char(ri.expiry_date,'YYYY-MM-DD') END
            ) ORDER BY poi.product_name_snapshot,poi.item_code_snapshot,ri.id
          )
          FROM public.purchase_receipt_items ri
          JOIN public.purchase_order_items poi
            ON poi.id=ri.purchase_order_item_id
           AND poi.organization_id=ri.organization_id
           AND poi.purchase_order_id=p_purchase_order_id
          WHERE ri.organization_id=v_org
            AND ri.receipt_id=page.id
        ),'[]'::jsonb)
      ) ORDER BY page.received_at DESC, page.id DESC
    ),
    '[]'::jsonb
  ) INTO v_receipts
  FROM (
    SELECT
      r.id,
      r.receipt_number,
      r.received_at,
      count(ri.id)::integer AS item_count
    FROM public.purchase_receipts r
    LEFT JOIN public.purchase_receipt_items ri
      ON ri.organization_id = r.organization_id
      AND ri.receipt_id = r.id
    WHERE r.organization_id = v_org
      AND r.purchase_order_id = p_purchase_order_id
    GROUP BY r.id, r.receipt_number, r.received_at
    ORDER BY r.received_at DESC, r.id DESC
    LIMIT p_limit OFFSET p_offset
  ) page;

  RETURN pg_catalog.jsonb_build_object(
    'receipts', v_receipts,
    'total_count', v_total,
    'limit', p_limit,
    'offset', p_offset,
    'has_more', p_offset + pg_catalog.jsonb_array_length(v_receipts) < v_total
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.get_purchase_receipt_print_data(
  p_receipt_id uuid
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_receipt public.purchase_receipts%ROWTYPE;
  v_purchase_order_number text;
  v_supplier_name text;
  v_warehouse_name text;
  v_currency text;
  v_line_count integer;
  v_line_costs_complete boolean;
  v_line_total numeric(15,2);
  v_costs_complete boolean;
  v_items jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id = v_profile
    AND p.auth_user_id = auth.uid()
    AND p.is_active = true;

  IF auth.uid() IS NULL OR v_profile IS NULL OR v_org IS NULL
     OR NOT public.purchase_orders_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'admin or manager role required for purchase receipt printing';
  END IF;

  IF p_receipt_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'purchase receipt ID is required';
  END IF;

  SELECT r.*
    INTO v_receipt
  FROM public.purchase_receipts r
  WHERE r.id = p_receipt_id
    AND r.organization_id = v_org;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'purchase receipt is not available in this organization';
  END IF;

  SELECT po.purchase_order_number, s.name, w.name, o.currency
    INTO v_purchase_order_number, v_supplier_name, v_warehouse_name, v_currency
  FROM public.purchase_orders po
  JOIN public.suppliers s
    ON s.id = po.supplier_id
   AND s.organization_id = po.organization_id
  JOIN public.warehouses w
    ON w.id = v_receipt.warehouse_id
   AND w.organization_id = v_org
  JOIN public.organizations o
    ON o.id = v_org
   AND o.is_active = true
  WHERE po.id = v_receipt.purchase_order_id
    AND po.organization_id = v_org;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'purchase receipt references are unavailable for printing';
  END IF;

  SELECT
    count(*)::integer,
    COALESCE(bool_and(ri.unit_cost IS NOT NULL AND ri.line_total IS NOT NULL), false),
    sum(ri.line_total)::numeric(15,2)
  INTO v_line_count, v_line_costs_complete, v_line_total
  FROM public.purchase_receipt_items ri
  WHERE ri.organization_id = v_org
    AND ri.receipt_id = v_receipt.id;

  IF v_line_count < 1 OR v_line_count > 100 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'purchase receipt item snapshot is outside the supported range';
  END IF;

  v_costs_complete :=
    v_receipt.received_cost IS NOT NULL
    AND v_line_costs_complete
    AND v_line_total IS NOT DISTINCT FROM v_receipt.received_cost;

  SELECT pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'item_code', poi.item_code_snapshot,
      'product_name', poi.product_name_snapshot,
      'unit', poi.unit_snapshot,
      'quantity_received', ri.quantity_received::text,
      'batch_number', ri.batch_number,
      'expiry_date', CASE WHEN ri.expiry_date IS NULL THEN NULL ELSE pg_catalog.to_char(ri.expiry_date,'YYYY-MM-DD') END,
      'unit_cost', CASE WHEN v_costs_complete THEN ri.unit_cost::text ELSE NULL END,
      'line_total', CASE WHEN v_costs_complete THEN ri.line_total::text ELSE NULL END
    ) ORDER BY poi.product_name_snapshot, poi.item_code_snapshot, poi.id, ri.id
  ) INTO v_items
  FROM public.purchase_receipt_items ri
  JOIN public.purchase_order_items poi
    ON poi.id = ri.purchase_order_item_id
    AND poi.organization_id = ri.organization_id
    AND poi.purchase_order_id = v_receipt.purchase_order_id
  WHERE ri.organization_id = v_org
    AND ri.receipt_id = v_receipt.id;

  IF v_items IS NULL OR pg_catalog.jsonb_array_length(v_items) <> v_line_count THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'purchase receipt item snapshot is incomplete';
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'receipt_number', v_receipt.receipt_number,
    'purchase_order_number', v_purchase_order_number,
    'supplier_name', v_supplier_name,
    'warehouse_name', v_warehouse_name,
    'received_at', v_receipt.received_at,
    'currency', v_currency,
    'costs_complete', v_costs_complete,
    'received_cost', CASE WHEN v_costs_complete THEN v_receipt.received_cost::text ELSE NULL END,
    'items', v_items
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.receive_purchase_order(uuid,jsonb,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.receive_purchase_order(uuid,jsonb,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.fetch_purchase_order_receipt_history(uuid,integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_purchase_order_receipt_history(uuid,integer,integer) TO authenticated;
REVOKE ALL ON FUNCTION public.get_purchase_receipt_print_data(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_purchase_receipt_print_data(uuid) TO authenticated;
COMMENT ON COLUMN public.purchase_receipt_items.batch_number IS
  'Supplier/manufacturer batch identifier captured on the physical receipt; null means the source did not provide one.';
COMMENT ON COLUMN public.purchase_receipt_items.expiry_date IS
  'Expiry date captured on the physical receipt; a date requires a batch number and cannot be expired when posted into available stock.';
COMMENT ON FUNCTION public.receive_purchase_order(uuid,jsonb,text,text) IS
  'Atomic purchase receiving with idempotent batch/expiry metadata capture, balance update, inventory movement and audit event. Batch/expiry remain receipt-line traceability only; available quantity remains the aggregate inventory balance.';
COMMENT ON FUNCTION public.fetch_purchase_order_receipt_history(uuid,integer,integer) IS
  'Manager/admin tenant-scoped saved receipt history, including bounded receipt-line batch and expiry metadata; no direct table access.';
COMMENT ON FUNCTION public.get_purchase_receipt_print_data(uuid) IS
  'Manager/admin tenant-scoped saved receipt print projection with batch/expiry traceability and cost fields withheld unless every line reconciles.';

-- SOURCE: 20261106113000_product_alternate_unit_conversions.sql
CREATE TABLE IF NOT EXISTS public.product_unit_conversions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  unit_name text NOT NULL CHECK (
    unit_name=pg_catalog.btrim(unit_name)
    AND pg_catalog.char_length(unit_name) BETWEEN 1 AND 40
  ),
  base_units_per_unit integer NOT NULL CHECK (base_units_per_unit BETWEEN 2 AND 1000000),
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  updated_at timestamptz NOT NULL DEFAULT pg_catalog.now()
);
GRANT ALL ON TABLE public."product_unit_conversions" TO service_role;
CREATE UNIQUE INDEX IF NOT EXISTS product_unit_conversions_name_unique
  ON public.product_unit_conversions(organization_id,product_id,pg_catalog.lower(unit_name));
CREATE INDEX IF NOT EXISTS product_unit_conversions_product_idx
  ON public.product_unit_conversions(organization_id,product_id);
ALTER TABLE public.product_unit_conversions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.product_unit_conversions FROM PUBLIC,anon,authenticated;
GRANT ALL ON TABLE public.product_unit_conversions TO service_role;
CREATE OR REPLACE FUNCTION public.get_product_unit_conversions(p_product_id uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_context jsonb;
  v_org uuid;
  v_is_staff boolean:=false;
  v_base_unit text;
  v_status text;
  v_units jsonb;
BEGIN
  IF p_product_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='product id is required';
  END IF;

  IF auth.uid() IS NULL THEN
    v_context:=public.get_public_storefront_context();
  ELSE
    v_context:=public.get_current_tenant_context();
  END IF;
  v_org:=NULLIF(v_context->>'organization_id','')::uuid;
  v_is_staff:=COALESCE(NULLIF(v_context->>'is_staff','')::boolean,false);
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active storefront organization required';
  END IF;

  SELECT p.unit,p.status INTO v_base_unit,v_status
    FROM public.products p
   WHERE p.id=p_product_id AND p.organization_id=v_org;
  IF NOT FOUND OR (NOT v_is_staff AND v_status<>'active') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='product is not available in the active organization';
  END IF;

  SELECT COALESCE(pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'unit_name',u.unit_name,
      'base_units_per_unit',u.base_units_per_unit
    ) ORDER BY u.base_units_per_unit,u.unit_name
  ),'[]'::jsonb)
  INTO v_units
  FROM public.product_unit_conversions u
  WHERE u.organization_id=v_org AND u.product_id=p_product_id;

  RETURN pg_catalog.jsonb_build_object(
    'base_unit',v_base_unit,
    'units',v_units
  );
END
$function$;
CREATE OR REPLACE FUNCTION public.save_product_unit_conversions(
  p_product_id uuid,
  p_units jsonb
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_base_unit text;
  v_line jsonb;
  v_name text;
  v_factor numeric;
  v_seen text[]:=ARRAY[]::text[];
  v_normalized jsonb:='[]'::jsonb;
  v_before jsonb;
  v_after jsonb;
  v_changed boolean:=false;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT EXISTS(
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
          AND p.organization_id=v_org AND p.is_active
     )
     OR NOT EXISTS(
       SELECT 1 FROM public.user_roles r
        WHERE r.profile_id=v_actor AND r.role IN('admin','manager')
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active admin or manager required to manage product units';
  END IF;
  IF p_product_id IS NULL OR p_units IS NULL
     OR pg_catalog.jsonb_typeof(p_units)<>'array'
     OR pg_catalog.jsonb_array_length(p_units)>20 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='provide up to 20 alternate product units';
  END IF;

  SELECT p.unit INTO v_base_unit
    FROM public.products p
   WHERE p.id=p_product_id AND p.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='product is not available in the active organization';
  END IF;

  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_units) LOOP
    IF pg_catalog.jsonb_typeof(v_line)<>'object'
       OR pg_catalog.jsonb_typeof(v_line->'unit_name')<>'string'
       OR pg_catalog.jsonb_typeof(v_line->'base_units_per_unit')<>'number' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='each alternate unit requires a name and numeric base-unit factor';
    END IF;
    v_name:=pg_catalog.btrim(v_line->>'unit_name');
    BEGIN
      v_factor:=(v_line->>'base_units_per_unit')::numeric;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid alternate unit conversion factor';
    END;
    IF v_name='' OR pg_catalog.char_length(v_name)>40
       OR pg_catalog.lower(v_name)=pg_catalog.lower(v_base_unit)
       OR v_factor IS NULL OR v_factor<>pg_catalog.trunc(v_factor)
       OR v_factor<2 OR v_factor>1000000 THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='alternate unit name or conversion factor is outside the supported range';
    END IF;
    IF pg_catalog.lower(v_name)=ANY(v_seen) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='alternate unit names must be unique per product';
    END IF;
    v_seen:=pg_catalog.array_append(v_seen,pg_catalog.lower(v_name));
    v_normalized:=v_normalized||pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('unit_name',v_name,'base_units_per_unit',v_factor::integer)
    );
  END LOOP;

  SELECT COALESCE(pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object('unit_name',u.unit_name,'base_units_per_unit',u.base_units_per_unit)
    ORDER BY pg_catalog.lower(u.unit_name)
  ),'[]'::jsonb)
  INTO v_before
  FROM public.product_unit_conversions u
  WHERE u.organization_id=v_org AND u.product_id=p_product_id;

  SELECT COALESCE(pg_catalog.jsonb_agg(value ORDER BY pg_catalog.lower(value->>'unit_name')),'[]'::jsonb)
  INTO v_after
  FROM pg_catalog.jsonb_array_elements(v_normalized) value;

  IF v_before IS DISTINCT FROM v_after THEN
    DELETE FROM public.product_unit_conversions
     WHERE organization_id=v_org AND product_id=p_product_id;
    INSERT INTO public.product_unit_conversions(
      organization_id,product_id,unit_name,base_units_per_unit
    )
    SELECT v_org,p_product_id,item->>'unit_name',(item->>'base_units_per_unit')::integer
      FROM pg_catalog.jsonb_array_elements(v_normalized) item;
    v_changed:=true;
    INSERT INTO public.audit_logs(
      organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
    ) VALUES(
      v_org,v_actor,'catalog.product_units_updated','product',p_product_id,
      pg_catalog.jsonb_build_object('base_unit',v_base_unit,'alternate_units',v_before),
      pg_catalog.jsonb_build_object('base_unit',v_base_unit,'alternate_units',v_after)
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'product_id',p_product_id,
    'base_unit',v_base_unit,
    'units',v_after,
    'changed',v_changed
  );
END
$function$;
CREATE OR REPLACE FUNCTION public.guard_product_base_unit_conversion_name()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF NEW.unit IS DISTINCT FROM OLD.unit AND EXISTS(
    SELECT 1 FROM public.product_unit_conversions u
     WHERE u.organization_id=NEW.organization_id
       AND u.product_id=NEW.id
       AND pg_catalog.lower(u.unit_name)=pg_catalog.lower(pg_catalog.btrim(NEW.unit))
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='new base unit conflicts with a saved alternate unit; update alternate units first';
  END IF;
  RETURN NEW;
END
$function$;
DROP TRIGGER IF EXISTS products_base_unit_conversion_guard ON public.products;
CREATE TRIGGER products_base_unit_conversion_guard
  BEFORE UPDATE OF unit ON public.products
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_product_base_unit_conversion_name();
REVOKE ALL ON FUNCTION public.get_product_unit_conversions(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_product_unit_conversions(uuid) TO anon,authenticated;
REVOKE ALL ON FUNCTION public.save_product_unit_conversions(uuid,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.save_product_unit_conversions(uuid,jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.guard_product_base_unit_conversion_name() FROM PUBLIC,anon,authenticated;
COMMENT ON TABLE public.product_unit_conversions IS
  'Tenant-scoped alternate product units. base_units_per_unit is an exact integer multiplier into products.unit; all order, price and stock contracts continue to use the base unit.';
COMMENT ON FUNCTION public.get_product_unit_conversions(uuid) IS
  'Returns only the base unit and its alternate-unit conversion names/factors for an active tenant-visible product; no sensitive price or stock fields.';
COMMENT ON FUNCTION public.save_product_unit_conversions(uuid,jsonb) IS
  'Admin/manager atomic replacement of one product alternate-unit conversion list with tenant derivation, base-unit uniqueness, exact integer multipliers and audit event.';

-- SOURCE: 20261106120000_admin_catalog_category_restore.sql
CREATE OR REPLACE FUNCTION public.restore_admin_catalog_category(p_category_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_category public.categories%ROWTYPE;
  v_rows integer;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles AS r
       WHERE r.profile_id = v_actor AND r.role IN ('admin', 'manager')
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles AS p
       WHERE p.id = v_actor AND p.auth_user_id = auth.uid()
         AND p.organization_id = v_org AND p.is_active = true
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active admin or manager profile required for catalog commands';
  END IF;

  IF p_category_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'category id is required';
  END IF;

  SELECT c.* INTO v_category
  FROM public.categories AS c
  WHERE c.id = p_category_id AND c.organization_id = v_org
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'category not found in organization';
  END IF;

  IF v_category.is_active = true THEN
    RETURN pg_catalog.jsonb_build_object(
      'id', p_category_id, 'is_active', true, 'restored', false
    );
  END IF;

  IF v_category.parent_id IS NOT NULL THEN
    PERFORM 1
    FROM public.categories AS parent
    WHERE parent.id = v_category.parent_id
      AND parent.organization_id = v_org
      AND parent.is_active = true
    FOR SHARE;

    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = '23503',
        MESSAGE = 'parent category must be restored before this category';
    END IF;
  END IF;

  -- Serialize with the existing create/rename commands for the same tenant/name.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      v_org::text || ':cat:' ||
      coalesce(v_category.parent_id::text, 'root') || ':' ||
      pg_catalog.lower(pg_catalog.btrim(v_category.name)),
      0
    )
  );

  IF EXISTS (
    SELECT 1
    FROM public.categories AS active_category
    WHERE active_category.organization_id = v_org
      AND active_category.parent_id IS NOT DISTINCT FROM v_category.parent_id
      AND active_category.is_active = true
      AND active_category.id <> p_category_id
      AND pg_catalog.lower(pg_catalog.btrim(active_category.name))
        = pg_catalog.lower(pg_catalog.btrim(v_category.name))
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '23505',
      MESSAGE = 'an active category with the same name already exists under this parent';
  END IF;

  UPDATE public.categories AS c
  SET is_active = true
  WHERE c.id = p_category_id AND c.organization_id = v_org
    AND c.is_active = false;

  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows <> 1 THEN
    RAISE EXCEPTION USING ERRCODE = '40001',
      MESSAGE = 'category state changed while restore was being applied';
  END IF;

  INSERT INTO public.audit_logs(
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  ) VALUES (
    v_org, v_actor, 'catalog.category_restored', 'category', p_category_id,
    pg_catalog.jsonb_build_object(
      'name', v_category.name,
      'parent_id', v_category.parent_id,
      'code', v_category.code,
      'is_active', false
    ),
    pg_catalog.jsonb_build_object(
      'name', v_category.name,
      'parent_id', v_category.parent_id,
      'code', v_category.code,
      'is_active', true
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', p_category_id, 'is_active', true, 'restored', true
  );
END
$function$;
REVOKE ALL ON FUNCTION public.restore_admin_catalog_category(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.restore_admin_catalog_category(uuid) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.restore_admin_catalog_category(uuid) TO authenticated;

-- SOURCE: 20261106130000_admin_product_full_metadata_atomic_save.sql
CREATE OR REPLACE FUNCTION public.save_admin_product_with_metadata(
  p_product_id uuid,
  p_payload jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_allowed_fields text[] := ARRAY[
    'name', 'item_code', 'barcode', 'unit', 'description', 'category_id',
    'base_price', 'price_wholesale_of_wholesale', 'price_wholesale', 'price_retail',
    'status', 'expected_base_price', 'expected_price_wholesale_of_wholesale',
    'expected_price_wholesale', 'expected_price_retail',
    'name_en', 'sku', 'is_featured', 'sort_order',
    'min_order_quantity', 'order_quantity_multiple'
  ]::text[];
  v_metadata_fields text[] := ARRAY[
    'name_en', 'sku', 'is_featured', 'sort_order',
    'min_order_quantity', 'order_quantity_multiple'
  ]::text[];
  v_unsupported_fields text;
  v_name_en text;
  v_sku text;
  v_is_featured boolean;
  v_sort_order numeric;
  v_min_order_quantity numeric;
  v_order_quantity_multiple numeric;
  v_product_id uuid;
  v_core_payload jsonb;
  v_core_result jsonb;
  v_before jsonb;
  v_current jsonb;
  v_after jsonb;
  v_metadata_changed boolean := false;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles AS r
       WHERE r.profile_id = v_actor AND r.role IN ('admin', 'manager')
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles AS p
       WHERE p.id = v_actor AND p.auth_user_id = auth.uid()
         AND p.organization_id = v_org AND p.is_active = true
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active admin or manager profile required for catalog commands';
  END IF;

  IF p_payload IS NULL OR pg_catalog.jsonb_typeof(p_payload) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product payload must be a JSON object';
  END IF;

  SELECT pg_catalog.string_agg(k.key_name, ', ' ORDER BY k.key_name)
    INTO v_unsupported_fields
  FROM pg_catalog.jsonb_object_keys(p_payload) AS k(key_name)
  WHERE NOT (k.key_name = ANY (v_allowed_fields));

  IF v_unsupported_fields IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product save payload contains unsupported fields',
      DETAIL = 'unsupported fields: ' || v_unsupported_fields;
  END IF;

  IF (p_payload ? 'name_en'
      AND pg_catalog.jsonb_typeof(p_payload->'name_en') NOT IN ('string', 'null'))
     OR (p_payload ? 'sku'
      AND pg_catalog.jsonb_typeof(p_payload->'sku') NOT IN ('string', 'null'))
     OR (p_payload ? 'is_featured'
      AND pg_catalog.jsonb_typeof(p_payload->'is_featured') IS DISTINCT FROM 'boolean')
     OR (p_payload ? 'sort_order'
      AND pg_catalog.jsonb_typeof(p_payload->'sort_order') IS DISTINCT FROM 'number')
     OR (p_payload ? 'min_order_quantity'
      AND pg_catalog.jsonb_typeof(p_payload->'min_order_quantity') IS DISTINCT FROM 'number')
     OR (p_payload ? 'order_quantity_multiple'
      AND pg_catalog.jsonb_typeof(p_payload->'order_quantity_multiple') IS DISTINCT FROM 'number') THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product metadata fields have invalid types';
  END IF;

  v_name_en := CASE WHEN p_payload ? 'name_en'
    THEN NULLIF(pg_catalog.btrim(p_payload->>'name_en'), '') ELSE NULL END;
  v_sku := CASE WHEN p_payload ? 'sku'
    THEN NULLIF(pg_catalog.btrim(p_payload->>'sku'), '') ELSE NULL END;

  IF (v_name_en IS NOT NULL AND pg_catalog.length(v_name_en) > 240)
     OR (v_sku IS NOT NULL AND pg_catalog.length(v_sku) > 80) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product metadata field length is invalid';
  END IF;

  BEGIN
    IF p_payload ? 'sort_order' THEN v_sort_order := (p_payload->>'sort_order')::numeric; END IF;
    IF p_payload ? 'min_order_quantity' THEN v_min_order_quantity := (p_payload->>'min_order_quantity')::numeric; END IF;
    IF p_payload ? 'order_quantity_multiple' THEN v_order_quantity_multiple := (p_payload->>'order_quantity_multiple')::numeric; END IF;
  EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product metadata numeric fields are invalid';
  END;

  IF (v_sort_order IS NOT NULL AND
      (v_sort_order <> pg_catalog.trunc(v_sort_order) OR v_sort_order < 0 OR v_sort_order > 1000000000))
     OR (v_min_order_quantity IS NOT NULL AND
      (v_min_order_quantity <> pg_catalog.trunc(v_min_order_quantity) OR v_min_order_quantity < 1 OR v_min_order_quantity > 10000))
     OR (v_order_quantity_multiple IS NOT NULL AND
      (v_order_quantity_multiple <> pg_catalog.trunc(v_order_quantity_multiple) OR v_order_quantity_multiple < 1 OR v_order_quantity_multiple > 10000)) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product metadata numeric fields are outside the supported range';
  END IF;

  IF p_product_id IS NULL THEN
    v_before := '{}'::jsonb;
  ELSE
    SELECT pg_catalog.jsonb_build_object(
      'name_en', p.name_en,
      'sku', p.sku,
      'is_featured', p.is_featured,
      'sort_order', p.sort_order,
      'min_order_quantity', p.min_order_quantity,
      'order_quantity_multiple', p.order_quantity_multiple
    )
    INTO v_before
    FROM public.products AS p
    WHERE p.id = p_product_id AND p.organization_id = v_org
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P0002',
        MESSAGE = 'product not found in organization';
    END IF;
  END IF;

  -- One canonical command owns product INSERT/UPDATE, pricing, stale-value checks and core audit.
  v_core_payload := p_payload - v_metadata_fields;
  v_core_result := public.save_admin_catalog_product(p_product_id, v_core_payload);

  IF pg_catalog.jsonb_typeof(v_core_result) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'catalog product command returned an invalid result';
  END IF;

  v_product_id := coalesce(NULLIF(v_core_result->>'id', '')::uuid, p_product_id);
  IF v_product_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'catalog product command did not return a product identifier';
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'name_en', p.name_en,
    'sku', p.sku,
    'is_featured', p.is_featured,
    'sort_order', p.sort_order,
    'min_order_quantity', p.min_order_quantity,
    'order_quantity_multiple', p.order_quantity_multiple
  )
  INTO v_current
  FROM public.products AS p
  WHERE p.id = v_product_id AND p.organization_id = v_org
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'saved product is outside the active organization';
  END IF;

  UPDATE public.products AS p
  SET name_en = CASE WHEN p_payload ? 'name_en' THEN v_name_en ELSE p.name_en END,
      sku = CASE WHEN p_payload ? 'sku' THEN v_sku ELSE p.sku END,
      is_featured = CASE WHEN p_payload ? 'is_featured' THEN (p_payload->>'is_featured')::boolean ELSE p.is_featured END,
      sort_order = CASE WHEN p_payload ? 'sort_order' THEN v_sort_order::integer ELSE p.sort_order END,
      min_order_quantity = CASE WHEN p_payload ? 'min_order_quantity' THEN v_min_order_quantity::integer ELSE p.min_order_quantity END,
      order_quantity_multiple = CASE WHEN p_payload ? 'order_quantity_multiple' THEN v_order_quantity_multiple::integer ELSE p.order_quantity_multiple END,
      updated_at = pg_catalog.now()
  WHERE p.id = v_product_id AND p.organization_id = v_org
  RETURNING pg_catalog.jsonb_build_object(
    'name_en', name_en,
    'sku', sku,
    'is_featured', is_featured,
    'sort_order', sort_order,
    'min_order_quantity', min_order_quantity,
    'order_quantity_multiple', order_quantity_multiple
  )
  INTO v_after;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'product metadata could not be persisted';
  END IF;

  v_metadata_changed := v_before IS DISTINCT FROM v_after;
  IF v_metadata_changed THEN
    INSERT INTO public.audit_logs(
      organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
    ) VALUES (
      v_org, v_actor, 'catalog.product_metadata_updated', 'product', v_product_id,
      v_before, v_after
    );
  END IF;

  RETURN coalesce(v_core_result, '{}'::jsonb)
    || pg_catalog.jsonb_build_object(
      'product_id', v_product_id,
      'metadata_updated', v_metadata_changed
    );
END
$function$;
REVOKE ALL ON FUNCTION public.save_admin_product_with_metadata(uuid, jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.save_admin_product_with_metadata(uuid, jsonb)
  TO authenticated;

-- SOURCE: 20261106130100_intelligence_decision_outcome_deferral.sql
ALTER TABLE public.decision_outcomes
  DROP CONSTRAINT IF EXISTS decision_outcomes_state_check;
ALTER TABLE public.decision_outcomes
  ADD CONSTRAINT decision_outcomes_state_check
  CHECK (state IN (
    'PROPOSED','IN_REVIEW','APPROVED','REJECTED','DEFERRED',
    'ASSIGNED','EXECUTING','EXECUTED','MEASURED'
  ));
ALTER TABLE public.decision_outcome_events
  DROP CONSTRAINT IF EXISTS decision_outcome_events_event_type_check;
ALTER TABLE public.decision_outcome_events
  ADD CONSTRAINT decision_outcome_events_event_type_check
  CHECK (event_type IN (
    'CREATE','SUBMIT_FOR_REVIEW','APPROVE','REJECT','DEFER',
    'ASSIGN','START_EXECUTION','COMPLETE_EXECUTION','MEASURE'
  ));
CREATE OR REPLACE FUNCTION public.defer_decision_outcome(
  p_outcome_id uuid,
  p_event_id text,
  p_idempotency_key text,
  p_expected_version integer,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid;
  v_org uuid;
  v_role text;
  v_state text;
  v_version integer;
  v_old_snapshot jsonb;
  v_new_snapshot jsonb;
  v_payload jsonb;
  v_result jsonb;
  v_existing_actor uuid;
  v_existing_payload jsonb;
  v_existing_snapshot jsonb;
BEGIN
  IF NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to defer a decision outcome';
  END IF;

  SELECT p.id,p.organization_id,r.role
    INTO v_actor,v_org,v_role
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id=p.id
   WHERE p.auth_user_id=auth.uid()
     AND p.is_active
     AND r.role IN ('admin','manager')
   ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END
   LIMIT 1;

  IF v_actor IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active finance organization required';
  END IF;
  IF p_outcome_id IS NULL
     OR p_event_id IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_event_id)) NOT BETWEEN 1 AND 100
     OR p_idempotency_key IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_idempotency_key)) NOT BETWEEN 1 AND 100
     OR p_expected_version IS NULL OR p_expected_version < 1
     OR p_reason IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_reason)) NOT BETWEEN 3 AND 2000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='decision deferral requires a valid id, version and reason';
  END IF;

  v_payload:=pg_catalog.jsonb_build_object(
    'outcomeId',p_outcome_id::text,
    'eventType','DEFER',
    'expectedVersion',p_expected_version,
    'reason',pg_catalog.btrim(p_reason),
    'ownerProfileId',NULL,
    'measuredOutcome',NULL
  );

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':'||p_idempotency_key,0)
  );

  SELECT e.actor_profile_id,e.command_payload,e.result_snapshot
    INTO v_existing_actor,v_existing_payload,v_existing_snapshot
    FROM public.decision_outcome_events e
   WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key;
  IF FOUND THEN
    IF v_existing_actor<>v_actor OR v_existing_payload IS DISTINCT FROM v_payload THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='decision deferral idempotency key payload conflict';
    END IF;
    RETURN v_existing_snapshot||pg_catalog.jsonb_build_object('duplicate',true);
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.decision_outcome_events e
     WHERE e.organization_id=v_org AND e.event_id=p_event_id
  ) THEN
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='decision outcome event id already exists';
  END IF;

  SELECT o.state,o.version
    INTO v_state,v_version
    FROM public.decision_outcomes o
   WHERE o.organization_id=v_org AND o.id=p_outcome_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='decision outcome is unavailable in the active organization';
  END IF;
  IF v_version<>p_expected_version THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='decision outcome version conflict; reload before retrying';
  END IF;
  IF v_state<>'IN_REVIEW' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only a decision under review may be deferred';
  END IF;

  v_old_snapshot:=public._decision_outcome_snapshot(v_org,p_outcome_id);
  UPDATE public.decision_outcomes
     SET state='DEFERRED',
         version=v_version+1,
         reason=pg_catalog.btrim(p_reason),
         updated_at=pg_catalog.clock_timestamp()
   WHERE organization_id=v_org AND id=p_outcome_id;

  v_new_snapshot:=public._decision_outcome_snapshot(v_org,p_outcome_id);
  v_result:=pg_catalog.jsonb_build_object('ok',true,'duplicate',false,'outcome',v_new_snapshot);

  INSERT INTO public.decision_outcome_events(
    organization_id,outcome_id,event_id,event_type,version_after,actor_profile_id,actor_role,
    idempotency_key,command_payload,result_snapshot
  ) VALUES (
    v_org,p_outcome_id,p_event_id,'DEFER',v_version+1,v_actor,v_role,
    p_idempotency_key,v_payload,v_result
  );

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'decision_outcome.deferred','decision_outcome',p_outcome_id,v_old_snapshot,v_new_snapshot);

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.defer_decision_outcome(uuid,text,text,integer,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.defer_decision_outcome(uuid,text,text,integer,text) TO authenticated;
COMMENT ON FUNCTION public.defer_decision_outcome(uuid,text,text,integer,text) IS
  'Atomically defers an IN_REVIEW decision with a mandatory reason, manager authorization, tenant/version checks, idempotency, append-only history and audit. Deferred decisions cannot be silently resumed.';

-- SOURCE: 20261106133000_intelligence_decision_deferral_resume.sql
ALTER TABLE public.decision_outcome_events
  DROP CONSTRAINT IF EXISTS decision_outcome_events_event_type_check;
ALTER TABLE public.decision_outcome_events
  ADD CONSTRAINT decision_outcome_events_event_type_check
  CHECK (event_type IN (
    'CREATE','SUBMIT_FOR_REVIEW','APPROVE','REJECT','DEFER','RESUBMIT_FOR_REVIEW',
    'ASSIGN','START_EXECUTION','COMPLETE_EXECUTION','MEASURE'
  ));
CREATE OR REPLACE FUNCTION public.resume_deferred_decision_outcome(
  p_outcome_id uuid,
  p_event_id text,
  p_idempotency_key text,
  p_expected_version integer,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid;
  v_org uuid;
  v_role text;
  v_state text;
  v_version integer;
  v_old_snapshot jsonb;
  v_new_snapshot jsonb;
  v_payload jsonb;
  v_result jsonb;
  v_existing_actor uuid;
  v_existing_payload jsonb;
  v_existing_snapshot jsonb;
BEGIN
  IF NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to resume a deferred decision';
  END IF;

  SELECT p.id,p.organization_id,r.role
    INTO v_actor,v_org,v_role
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id=p.id
   WHERE p.auth_user_id=auth.uid()
     AND p.is_active
     AND r.role IN ('admin','manager')
   ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END
   LIMIT 1;

  IF v_actor IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active finance organization required';
  END IF;
  IF p_outcome_id IS NULL
     OR p_event_id IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_event_id)) NOT BETWEEN 1 AND 100
     OR p_idempotency_key IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_idempotency_key)) NOT BETWEEN 1 AND 100
     OR p_expected_version IS NULL OR p_expected_version < 1
     OR p_reason IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_reason)) NOT BETWEEN 3 AND 2000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='decision resubmission requires a valid id, version and reason';
  END IF;

  v_payload:=pg_catalog.jsonb_build_object(
    'outcomeId',p_outcome_id::text,
    'eventType','RESUBMIT_FOR_REVIEW',
    'expectedVersion',p_expected_version,
    'reason',pg_catalog.btrim(p_reason),
    'ownerProfileId',NULL,
    'measuredOutcome',NULL
  );

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':'||p_idempotency_key,0)
  );

  SELECT e.actor_profile_id,e.command_payload,e.result_snapshot
    INTO v_existing_actor,v_existing_payload,v_existing_snapshot
    FROM public.decision_outcome_events e
   WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key;
  IF FOUND THEN
    IF v_existing_actor<>v_actor OR v_existing_payload IS DISTINCT FROM v_payload THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='decision resubmission idempotency key payload conflict';
    END IF;
    RETURN v_existing_snapshot||pg_catalog.jsonb_build_object('duplicate',true);
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.decision_outcome_events e
     WHERE e.organization_id=v_org AND e.event_id=p_event_id
  ) THEN
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='decision outcome event id already exists';
  END IF;

  SELECT o.state,o.version
    INTO v_state,v_version
    FROM public.decision_outcomes o
   WHERE o.organization_id=v_org AND o.id=p_outcome_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='decision outcome is unavailable in the active organization';
  END IF;
  IF v_version<>p_expected_version THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='decision outcome version conflict; reload before retrying';
  END IF;
  IF v_state<>'DEFERRED' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only a deferred decision may be resubmitted for review';
  END IF;

  v_old_snapshot:=public._decision_outcome_snapshot(v_org,p_outcome_id);
  UPDATE public.decision_outcomes
     SET state='IN_REVIEW',
         version=v_version+1,
         reason=pg_catalog.btrim(p_reason),
         updated_at=pg_catalog.clock_timestamp()
   WHERE organization_id=v_org AND id=p_outcome_id;

  v_new_snapshot:=public._decision_outcome_snapshot(v_org,p_outcome_id);
  v_result:=pg_catalog.jsonb_build_object('ok',true,'duplicate',false,'outcome',v_new_snapshot);

  INSERT INTO public.decision_outcome_events(
    organization_id,outcome_id,event_id,event_type,version_after,actor_profile_id,actor_role,
    idempotency_key,command_payload,result_snapshot
  ) VALUES (
    v_org,p_outcome_id,p_event_id,'RESUBMIT_FOR_REVIEW',v_version+1,v_actor,v_role,
    p_idempotency_key,v_payload,v_result
  );

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'decision_outcome.resubmitted_for_review','decision_outcome',p_outcome_id,v_old_snapshot,v_new_snapshot);

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.resume_deferred_decision_outcome(uuid,text,text,integer,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.resume_deferred_decision_outcome(uuid,text,text,integer,text) TO authenticated;
COMMENT ON FUNCTION public.resume_deferred_decision_outcome(uuid,text,text,integer,text) IS
  'Atomically returns a DEFERRED decision to IN_REVIEW with a mandatory reason, manager authorization, tenant/version checks, idempotency, immutable event history and audit.';

-- SOURCE: 20261106140000_staff_product_image_atomic_link.sql
CREATE OR REPLACE FUNCTION public.set_staff_product_image(
  p_product_id uuid,
  p_expected_image_url text,
  p_image_url text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid;
  v_organization uuid;
  v_current_image_url text;
BEGIN
  SELECT p.id, p.organization_id
    INTO v_actor, v_organization
    FROM public.profiles AS p
   WHERE p.auth_user_id = auth.uid()
     AND p.is_active = true;

  IF v_actor IS NULL OR v_organization IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active organization profile required for product image changes';
  END IF;

  IF NOT EXISTS (
    SELECT 1
      FROM public.user_roles AS r
     WHERE r.profile_id = v_actor
       AND r.role IN ('admin', 'manager', 'staff')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'product image permission required';
  END IF;

  IF p_product_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product id is required';
  END IF;

  IF p_image_url IS NOT NULL AND (
    length(p_image_url) > 2048
    OR p_image_url !~ '^https://'
    OR position(
      '/object/public/product-images/' || v_organization::text || '/' || p_product_id::text || '/'
      IN p_image_url
    ) = 0
    OR right(p_image_url, 5) <> '.webp'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product image URL must be a same-tenant WebP object';
  END IF;

  SELECT p.image_url
    INTO v_current_image_url
    FROM public.products AS p
   WHERE p.id = p_product_id
     AND p.organization_id = v_organization
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'product is not available in the active organization';
  END IF;

  IF v_current_image_url IS DISTINCT FROM p_expected_image_url THEN
    RAISE EXCEPTION USING ERRCODE = '40001',
      MESSAGE = 'product image changed; reload before retrying';
  END IF;

  IF v_current_image_url IS NOT DISTINCT FROM p_image_url THEN
    RETURN pg_catalog.jsonb_build_object(
      'id', p_product_id,
      'image_url', v_current_image_url,
      'changed', false
    );
  END IF;

  UPDATE public.products AS p
     SET image_url = p_image_url,
         updated_at = pg_catalog.now()
   WHERE p.id = p_product_id
     AND p.organization_id = v_organization;

  INSERT INTO public.audit_logs (
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  ) VALUES (
    v_organization,
    v_actor,
    'catalog.product_image_updated',
    'product',
    p_product_id,
    pg_catalog.jsonb_build_object('image_url', v_current_image_url),
    pg_catalog.jsonb_build_object('image_url', p_image_url)
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', p_product_id,
    'image_url', p_image_url,
    'changed', true
  );
END
$function$;
REVOKE ALL ON FUNCTION public.set_staff_product_image(uuid, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_staff_product_image(uuid, text, text)
  TO authenticated;
COMMENT ON FUNCTION public.set_staff_product_image(uuid, text, text) IS
  'Atomically links or unlinks a same-tenant product WebP image for active admin/manager/staff users, checks the previous image URL as an optimistic version and appends a product-image audit event.';

-- SOURCE: 20261106150000_product_gallery_images.sql
ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS image_gallery_urls text[] NOT NULL DEFAULT '{}'::text[];
GRANT SELECT (image_gallery_urls)
  ON TABLE public.products TO anon, authenticated;
CREATE OR REPLACE FUNCTION public.mutate_staff_product_gallery_image(
  p_product_id uuid,
  p_image_url text,
  p_action text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid;
  v_organization uuid;
  v_images text[];
  v_next_images text[];
  v_event text;
BEGIN
  SELECT p.id, p.organization_id INTO v_actor, v_organization
    FROM public.profiles AS p
   WHERE p.auth_user_id = auth.uid() AND p.is_active = true;

  IF v_actor IS NULL OR v_organization IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active organization profile required for product gallery changes';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.user_roles AS r
     WHERE r.profile_id = v_actor AND r.role IN ('admin', 'manager', 'staff')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'product gallery permission required';
  END IF;
  IF p_product_id IS NULL OR p_action IS NULL OR p_action NOT IN ('add', 'remove')
     OR p_image_url IS NULL OR length(p_image_url) > 2048
     OR p_image_url !~ '^https://'
     OR position('/object/public/product-images/' || v_organization::text || '/' || p_product_id::text || '/' IN p_image_url) = 0
     OR right(p_image_url, 5) <> '.webp' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'invalid same-tenant WebP gallery image request';
  END IF;

  SELECT coalesce(p.image_gallery_urls, '{}'::text[]) INTO v_images
    FROM public.products AS p
   WHERE p.id = p_product_id AND p.organization_id = v_organization
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'product is not available in the active organization';
  END IF;

  IF p_action = 'add' THEN
    IF p_image_url = ANY(v_images) THEN
      RETURN pg_catalog.jsonb_build_object('id', p_product_id, 'image_url', p_image_url,
        'image_gallery_urls', to_jsonb(v_images), 'changed', false);
    END IF;
    IF cardinality(v_images) >= 8 THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'product gallery limit of eight images reached';
    END IF;
    v_next_images := array_append(v_images, p_image_url);
    v_event := 'catalog.product_gallery_image_added';
  ELSE
    IF NOT (p_image_url = ANY(v_images)) THEN
      RAISE EXCEPTION USING ERRCODE = '40001', MESSAGE = 'gallery image changed; reload before retrying';
    END IF;
    v_next_images := array_remove(v_images, p_image_url);
    v_event := 'catalog.product_gallery_image_removed';
  END IF;

  UPDATE public.products AS p
     SET image_gallery_urls = v_next_images, updated_at = pg_catalog.now()
   WHERE p.id = p_product_id AND p.organization_id = v_organization;

  INSERT INTO public.audit_logs (
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  ) VALUES (
    v_organization, v_actor, v_event, 'product', p_product_id,
    pg_catalog.jsonb_build_object('image_gallery_urls', to_jsonb(v_images)),
    pg_catalog.jsonb_build_object('image_gallery_urls', to_jsonb(v_next_images))
  );

  RETURN pg_catalog.jsonb_build_object('id', p_product_id, 'image_url', p_image_url,
    'image_gallery_urls', to_jsonb(v_next_images), 'changed', true);
END
$function$;
REVOKE ALL ON FUNCTION public.mutate_staff_product_gallery_image(uuid, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mutate_staff_product_gallery_image(uuid, text, text)
  TO authenticated;
COMMENT ON FUNCTION public.mutate_staff_product_gallery_image(uuid, text, text) IS
  'Adds or removes up to eight tenant-owned WebP product gallery images for active admin/manager/staff users, with product row locking and append-only audit events.';

-- SOURCE: 20261106160000_product_media_gallery_lifecycle.sql
COMMENT ON COLUMN public.products.image_gallery_urls IS 'DEPRECATED: product_media is the canonical gallery';
GRANT SELECT ON TABLE public.product_media TO anon, authenticated;
REVOKE INSERT, UPDATE, DELETE ON TABLE public.product_media FROM PUBLIC, anon, authenticated;
DROP POLICY IF EXISTS public_read_product_media ON public.product_media;
DROP POLICY IF EXISTS staff_all_product_media ON public.product_media;
DROP POLICY IF EXISTS product_media_tenant_read ON public.product_media;
CREATE POLICY product_media_tenant_read
  ON public.product_media
  FOR SELECT
  TO anon, authenticated
  USING (
    EXISTS (
      SELECT 1
        FROM public.products AS p
       WHERE p.id = product_media.product_id
         AND (
           (
             p.organization_id = public.public_storefront_organization_id()
             AND p.status = 'active'
           )
           OR (
             auth.uid() IS NOT NULL
             AND p.organization_id = public.current_organization_id()
             AND public.is_staff()
           )
         )
    )
  );
CREATE OR REPLACE FUNCTION public.mutate_staff_product_gallery_image(
  p_product_id uuid,
  p_image_url text,
  p_action text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid;
  v_organization uuid;
  v_media_id uuid;
  v_sort_order integer;
  v_media_count integer;
  v_old_value jsonb;
  v_new_value jsonb;
  v_event text;
BEGIN
  SELECT p.id, p.organization_id
    INTO v_actor, v_organization
    FROM public.profiles AS p
   WHERE p.auth_user_id = auth.uid()
     AND p.is_active = true
     AND EXISTS (
       SELECT 1
         FROM public.user_roles AS r
        WHERE r.profile_id = p.id
          AND r.role IN ('admin', 'manager', 'staff')
     )
   ORDER BY p.created_at, p.id
   LIMIT 1;

  IF v_actor IS NULL OR v_organization IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active staff organization required for product gallery changes';
  END IF;

  IF p_product_id IS NULL
     OR p_action IS NULL
     OR p_action NOT IN ('add', 'remove')
     OR p_image_url IS NULL
     OR length(p_image_url) > 2048
     OR p_image_url !~ '^https://'
     OR position(
       '/object/public/product-images/' || v_organization::text || '/' || p_product_id::text || '/'
       IN p_image_url
     ) = 0
     OR right(p_image_url, 5) <> '.webp' THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'invalid same-tenant product gallery image request';
  END IF;

  PERFORM 1
    FROM public.products AS p
   WHERE p.id = p_product_id
     AND p.organization_id = v_organization
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'product is not available in the active organization';
  END IF;

  IF p_action = 'add' THEN
    SELECT pm.id
      INTO v_media_id
      FROM public.product_media AS pm
     WHERE pm.product_id = p_product_id
       AND pm.url = p_image_url
       AND pm.is_primary = false
     LIMIT 1;

    IF v_media_id IS NOT NULL THEN
      RETURN pg_catalog.jsonb_build_object(
        'id', p_product_id,
        'image_url', p_image_url,
        'changed', false
      );
    END IF;

    SELECT count(*)::integer, coalesce(max(pm.sort_order), -1) + 1
      INTO v_media_count, v_sort_order
      FROM public.product_media AS pm
     WHERE pm.product_id = p_product_id
       AND pm.is_primary = false;

    IF v_media_count >= 8 THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'product gallery limit of eight additional images reached';
    END IF;

    INSERT INTO public.product_media (
      product_id, url, alt_text, sort_order, is_primary
    ) VALUES (
      p_product_id, p_image_url, NULL, v_sort_order, false
    )
    RETURNING id INTO v_media_id;

    v_event := 'catalog.product_gallery_image_added';
    v_old_value := NULL;
    v_new_value := pg_catalog.jsonb_build_object(
      'media_id', v_media_id,
      'url', p_image_url,
      'sort_order', v_sort_order,
      'is_primary', false
    );
  ELSE
    DELETE FROM public.product_media AS pm
     WHERE pm.product_id = p_product_id
       AND pm.url = p_image_url
       AND pm.is_primary = false
    RETURNING pm.id INTO v_media_id;

    IF v_media_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '40001',
        MESSAGE = 'gallery image changed; reload before retrying';
    END IF;

    v_event := 'catalog.product_gallery_image_removed';
    v_old_value := pg_catalog.jsonb_build_object(
      'media_id', v_media_id,
      'url', p_image_url,
      'is_primary', false
    );
    v_new_value := NULL;
  END IF;

  UPDATE public.products AS p
     SET updated_at = pg_catalog.now()
   WHERE p.id = p_product_id
     AND p.organization_id = v_organization;

  INSERT INTO public.audit_logs (
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  ) VALUES (
    v_organization,
    v_actor,
    v_event,
    'product',
    p_product_id,
    v_old_value,
    v_new_value
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', p_product_id,
    'image_url', p_image_url,
    'changed', true
  );
END
$function$;
REVOKE ALL ON FUNCTION public.mutate_staff_product_gallery_image(uuid, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mutate_staff_product_gallery_image(uuid, text, text)
  TO authenticated;
COMMENT ON FUNCTION public.mutate_staff_product_gallery_image(uuid, text, text) IS
  'Adds/removes up to eight non-primary product_media rows for an active same-tenant admin/manager/staff actor. Validates the owned WebP storage path, locks the product, blocks direct browser media DML and records append-only audit events.';

-- SOURCE: 20261106170000_customer_quote_pipeline_intelligence.sql
CREATE INDEX IF NOT EXISTS sales_quotes_organization_created_at_idx
  ON public.sales_quotes(organization_id,created_at DESC);
CREATE OR REPLACE FUNCTION public.fetch_customer_quote_pipeline(p_from date,p_to date)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_as_of timestamptz := pg_catalog.now();
  v_total integer; v_requested integer; v_quoted integer;
  v_accepted integer; v_rejected integer; v_expired integer;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active staff permission required for customer quote pipeline';
  END IF;
  IF v_actor IS NULL OR v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.profiles p
     WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
       AND p.is_active AND p.organization_id=v_org
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active organization profile required for customer quote pipeline';
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_from>p_to OR (p_to-p_from)>730 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='customer quote pipeline period is invalid';
  END IF;
  SELECT pg_catalog.count(*)::integer,
    pg_catalog.count(*) FILTER (WHERE q.status='requested')::integer,
    pg_catalog.count(*) FILTER (WHERE q.status='quoted')::integer,
    pg_catalog.count(*) FILTER (WHERE q.status='accepted')::integer,
    pg_catalog.count(*) FILTER (WHERE q.status='rejected')::integer,
    pg_catalog.count(*) FILTER (WHERE q.status='expired')::integer
   INTO v_total,v_requested,v_quoted,v_accepted,v_rejected,v_expired
   FROM public.sales_quotes q
  WHERE q.organization_id=v_org
    AND q.created_at >= (p_from::timestamp AT TIME ZONE 'UTC')
    AND q.created_at < ((p_to+1)::timestamp AT TIME ZONE 'UTC');
  RETURN pg_catalog.jsonb_build_object(
    'asOf',v_as_of,'period',pg_catalog.jsonb_build_object('from',p_from,'to',p_to,'timeZone','UTC'),
    'completePopulation',true,'totalQuotes',v_total,'requestedForPricing',v_requested,
    'awaitingCustomerResponse',v_quoted,'accepted',v_accepted,'rejected',v_rejected,
    'expired',v_expired,'sideEffects','NONE'
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_customer_quote_pipeline(date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_customer_quote_pipeline(date,date) TO authenticated;
COMMENT ON FUNCTION public.fetch_customer_quote_pipeline(date,date) IS
 'Read-only staff aggregate over same-organization sales_quotes created_at cohort. Returns status counts only. Accepted quotes are not represented as orders; sales_quotes has no order foreign key. No response-time or order-conversion metric is emitted.';

-- SOURCE: 20261106180000_admin_workspace_global_search.sql
CREATE OR REPLACE FUNCTION public.search_admin_workspace(
  p_query text,
  p_limit integer DEFAULT 30
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_roles text[];
  v_query text := pg_catalog.left(pg_catalog.btrim(coalesce(p_query, '')), 120);
  v_limit integer := LEAST(50, GREATEST(1, coalesce(p_limit, 30)));
  v_items jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT EXISTS (
       SELECT 1
         FROM public.profiles p
        WHERE p.id = v_actor
          AND p.auth_user_id = auth.uid()
          AND p.organization_id = v_org
          AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active organization profile required for workspace search';
  END IF;

  SELECT coalesce(pg_catalog.array_agg(DISTINCT r.role::text), ARRAY[]::text[])
    INTO v_roles
    FROM public.user_roles r
   WHERE r.profile_id = v_actor;

  IF pg_catalog.cardinality(v_roles) = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active organization role required for workspace search';
  END IF;
  IF pg_catalog.char_length(v_query) < 2 THEN
    RETURN pg_catalog.jsonb_build_object('query', v_query, 'items', '[]'::jsonb, 'returned_count', 0);
  END IF;
  IF p_limit IS NOT NULL AND (p_limit < 1 OR p_limit > 50) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'workspace search limit must be between 1 and 50';
  END IF;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'kind', page.kind, 'id', page.id::text, 'title', page.title,
        'subtitle', page.subtitle, 'status', page.status,
        'route', page.route, 'created_at', page.created_at
      ) ORDER BY page.priority, page.created_at DESC NULLS LAST, page.id
    ),
    '[]'::jsonb
  )
    INTO v_items
    FROM (
      SELECT * FROM (
        SELECT
          1 AS priority, 'product'::text AS kind, p.id, p.name::text AS title,
          pg_catalog.concat_ws(' · ', nullif(p.item_code, ''), nullif(p.status::text, '')) AS subtitle,
          p.status::text AS status, '/admin/products'::text AS route, p.created_at
        FROM public.products p
        WHERE v_roles && ARRAY['admin','manager','staff']::text[]
          AND p.organization_id = v_org
          AND (
            pg_catalog.strpos(pg_catalog.lower(p.name), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(p.item_code, '')), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(p.sku, '')), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(p.barcode, '')), pg_catalog.lower(v_query)) > 0
          )

        UNION ALL

        SELECT
          2, 'supplier', s.id, s.name::text,
          pg_catalog.concat_ws(' · ', nullif(s.supplier_code, ''), nullif(s.status::text, '')) AS subtitle,
          s.status::text, '/admin/suppliers', s.created_at
        FROM public.suppliers s
        WHERE v_roles && ARRAY['admin','manager','staff']::text[]
          AND s.organization_id = v_org
          AND (
            pg_catalog.strpos(pg_catalog.lower(s.name), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(s.supplier_code, '')), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(s.contact_name, '')), pg_catalog.lower(v_query)) > 0
          )

        UNION ALL

        SELECT
          3, 'customer', c.id, c.business_name::text,
          pg_catalog.concat_ws(' · ', nullif(c.customer_code, ''), nullif(c.status::text, '')) AS subtitle,
          c.status::text, '/admin/customers', c.created_at
        FROM public.customers c
        WHERE v_roles && ARRAY['admin','manager','staff','customer_manager']::text[]
          AND c.organization_id = v_org
          AND (
            pg_catalog.strpos(pg_catalog.lower(c.business_name), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(c.contact_name, '')), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(c.customer_code, '')), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(c.phone, '')), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(c.email, '')), pg_catalog.lower(v_query)) > 0
          )

        UNION ALL

        SELECT
          4, 'order', o.id, o.order_code::text,
          pg_catalog.concat_ws(' · ', nullif(o.status::text, ''), nullif(c.business_name, '')) AS subtitle,
          o.status::text, '/admin/orders', o.created_at
        FROM public.orders o
        LEFT JOIN public.customers c
          ON c.id = o.customer_id AND c.organization_id = o.organization_id
        WHERE v_roles && ARRAY['admin','manager','staff']::text[]
          AND o.organization_id = v_org
          AND (
            pg_catalog.strpos(pg_catalog.lower(o.order_code), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(o.status::text, '')), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(c.business_name, '')), pg_catalog.lower(v_query)) > 0
          )

        UNION ALL

        SELECT
          5, 'invoice', i.id, i.invoice_number::text,
          pg_catalog.concat_ws(' · ', nullif(i.status::text, ''), nullif(c.business_name, '')) AS subtitle,
          i.status::text, '/admin/finance', i.issued_at
        FROM public.customer_invoices i
        LEFT JOIN public.customers c
          ON c.id = i.customer_id AND c.organization_id = i.organization_id
        WHERE v_roles && ARRAY['admin','manager','accountant']::text[]
          AND i.organization_id = v_org
          AND (
            pg_catalog.strpos(pg_catalog.lower(i.invoice_number), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(i.status::text, '')), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(c.business_name, '')), pg_catalog.lower(v_query)) > 0
          )

        UNION ALL

        SELECT
          6, 'purchase_order', po.id, po.purchase_order_number::text,
          pg_catalog.concat_ws(' · ', nullif(po.status, ''), nullif(s.name, '')) AS subtitle,
          po.status, '/admin/purchase-orders', po.created_at
        FROM public.purchase_orders po
        JOIN public.suppliers s
          ON s.id = po.supplier_id AND s.organization_id = po.organization_id
        WHERE v_roles && ARRAY['admin','manager']::text[]
          AND po.organization_id = v_org
          AND (
            pg_catalog.strpos(pg_catalog.lower(po.purchase_order_number), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(po.status, '')), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(s.name, '')), pg_catalog.lower(v_query)) > 0
          )

        UNION ALL

        SELECT
          7, 'task', t.id, t.title::text,
          pg_catalog.concat_ws(' · ', nullif(t.task_role, ''), nullif(t.priority, '')) AS subtitle,
          t.status::text, '/admin/tasks', t.created_at
        FROM public.ai_tasks t
        WHERE v_roles && ARRAY['admin','manager','staff','accountant']::text[]
          AND t.organization_id = v_org
          AND public.can_view_operational_task_role(t.task_role)
          AND (
            pg_catalog.strpos(pg_catalog.lower(t.title), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(t.task_type, '')), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(t.source_entity_type, '')), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(t.source_entity_id::text, '')), pg_catalog.lower(v_query)) > 0
          )

        UNION ALL

        SELECT
          8, 'import', j.id, coalesce(nullif(j.file_name, ''), 'دفعة استيراد')::text,
          pg_catalog.concat_ws(' · ', nullif(j.status, ''), nullif(j.job_type, ''), nullif(j.period_key, '')) AS subtitle,
          j.status::text, '/admin/data', j.created_at
        FROM public.import_jobs j
        WHERE v_roles && ARRAY['admin','manager']::text[]
          AND j.organization_id = v_org
          AND (
            pg_catalog.strpos(pg_catalog.lower(coalesce(j.file_name, '')), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(j.status, '')), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(j.job_type, '')), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(j.period_key, '')), pg_catalog.lower(v_query)) > 0
          )

        UNION ALL

        SELECT
          9, 'decision', d.id, d.candidate_id::text,
          pg_catalog.concat_ws(' · ', nullif(d.state::text, ''), nullif(d.rule_id, '')) AS subtitle,
          d.state::text, '/admin/intelligence', d.updated_at
        FROM public.decision_outcomes d
        WHERE v_roles && ARRAY['admin','manager']::text[]
          AND d.organization_id = v_org
          AND (
            pg_catalog.strpos(pg_catalog.lower(d.candidate_id), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(d.rule_id), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(d.reason, '')), pg_catalog.lower(v_query)) > 0
          )

        UNION ALL

        SELECT
          10, 'audit', a.id, a.action::text,
          pg_catalog.concat_ws(' · ', nullif(a.entity_type, ''), a.entity_id::text) AS subtitle,
          NULL::text, '/admin/audit', a.created_at
        FROM public.audit_logs a
        WHERE v_roles && ARRAY['admin','manager']::text[]
          AND a.organization_id = v_org
          AND (
            pg_catalog.strpos(pg_catalog.lower(a.action), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(coalesce(a.entity_type, '')), pg_catalog.lower(v_query)) > 0
            OR pg_catalog.strpos(pg_catalog.lower(a.entity_id::text), pg_catalog.lower(v_query)) > 0
          )
      ) matches
      ORDER BY priority, created_at DESC NULLS LAST, id
      LIMIT v_limit
    ) page;

  RETURN pg_catalog.jsonb_build_object(
    'query', v_query, 'items', v_items,
    'returned_count', pg_catalog.jsonb_array_length(v_items)
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.search_admin_workspace(text, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.search_admin_workspace(text, integer) TO authenticated;
COMMENT ON FUNCTION public.search_admin_workspace(text, integer) IS
  'Bounded tenant-scoped admin search returning references and non-financial labels only; destination authorization remains authoritative.';

-- SOURCE: 20261106180100_intelligence_shift_handover_acceptance_lookup.sql
CREATE OR REPLACE FUNCTION public.fetch_operational_shift_handover_acceptance(
  p_current_shift_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_shift public.operational_shifts%ROWTYPE;
  v_handover public.operational_shift_handover_events%ROWTYPE;
  v_accepted_at timestamptz;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR p_current_shift_id IS NULL
     OR NOT (public.is_staff() OR public.can_manage_finance()) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active same-organization staff profile is required to inspect handover acceptance';
  END IF;

  SELECT s.* INTO v_shift
    FROM public.operational_shifts s
   WHERE s.id=p_current_shift_id
     AND s.organization_id=v_org;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='shift is unavailable in the current organization';
  END IF;

  IF v_shift.previous_shift_id IS NULL OR v_shift.owner_profile_id IS DISTINCT FROM v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='only the incoming owner may read the handover acceptance reference';
  END IF;

  SELECT e.* INTO v_handover
    FROM public.operational_shift_handover_events e
   WHERE e.organization_id=v_org
     AND e.current_shift_id=v_shift.id
     AND e.incoming_owner_profile_id=v_actor
     AND e.action='RECORDED'
   ORDER BY e.created_at DESC,e.id DESC
   LIMIT 1;

  IF NOT FOUND THEN
    RETURN pg_catalog.jsonb_build_object(
      'current_shift_id',v_shift.id,
      'required',true,
      'handover_id',NULL,
      'accepted_at',NULL
    );
  END IF;

  SELECT a.created_at INTO v_accepted_at
    FROM public.operational_shift_handover_events a
   WHERE a.organization_id=v_org
     AND a.handover_id=v_handover.id
     AND a.action='ACCEPTED'
   ORDER BY a.created_at DESC,a.id DESC
   LIMIT 1;

  RETURN pg_catalog.jsonb_build_object(
    'current_shift_id',v_shift.id,
    'required',true,
    'handover_id',v_handover.id,
    'accepted_at',v_accepted_at
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_operational_shift_handover_acceptance(uuid)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_operational_shift_handover_acceptance(uuid)
  TO authenticated;
COMMENT ON FUNCTION public.fetch_operational_shift_handover_acceptance(uuid) IS
  'Returns only the tenant-scoped handover event ID and acceptance timestamp to the authenticated incoming shift owner. Acceptance itself remains a separate idempotent, append-only command that revalidates the owner.';

-- SOURCE: 20261106190000_intelligence_sales_order_status_summary.sql
CREATE OR REPLACE FUNCTION public.fetch_intelligence_sales_order_status_summary()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_as_of timestamptz:=pg_catalog.now();
  v_total bigint:=0;
  v_draft bigint:=0;
  v_pending bigint:=0;
  v_confirmed bigint:=0;
  v_processing bigint:=0;
  v_shipped bigint:=0;
  v_delivered bigint:=0;
  v_cancelled bigint:=0;
  v_unknown bigint:=0;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active staff permission required to read the sales-order status summary';
  END IF;

  IF NOT EXISTS(
    SELECT 1 FROM public.profiles p
     WHERE p.id=v_actor
       AND p.organization_id=v_org
       AND p.is_active
       AND p.auth_user_id=auth.uid()
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active same-organization staff profile required';
  END IF;

  SELECT
    count(*),
    count(*) FILTER (WHERE o.status='draft'),
    count(*) FILTER (WHERE o.status='pending'),
    count(*) FILTER (WHERE o.status='confirmed'),
    count(*) FILTER (WHERE o.status='processing'),
    count(*) FILTER (WHERE o.status='shipped'),
    count(*) FILTER (WHERE o.status='delivered'),
    count(*) FILTER (WHERE o.status='cancelled'),
    count(*) FILTER (WHERE o.status IS NULL OR o.status NOT IN
      ('draft','pending','confirmed','processing','shipped','delivered','cancelled'))
  INTO v_total,v_draft,v_pending,v_confirmed,v_processing,v_shipped,v_delivered,v_cancelled,v_unknown
  FROM public.orders o
  WHERE o.organization_id=v_org;

  RETURN pg_catalog.jsonb_build_object(
    'status',CASE WHEN v_total=0 THEN 'EMPTY' WHEN v_unknown>0 THEN 'PARTIAL' ELSE 'READY' END,
    'asOf',v_as_of,
    'scope','CURRENT_ORGANIZATION_STAFF_ORDER_STATUS_AGGREGATE',
    'totalCount',v_total,
    'completePopulation',(v_unknown=0),
    'unknownStatusCount',v_unknown,
    'countsByStatus',pg_catalog.jsonb_build_object(
      'draft',v_draft,'pending',v_pending,'confirmed',v_confirmed,
      'processing',v_processing,'shipped',v_shipped,
      'delivered',v_delivered,'cancelled',v_cancelled
    )
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_intelligence_sales_order_status_summary()
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_intelligence_sales_order_status_summary()
  TO authenticated;
COMMENT ON FUNCTION public.fetch_intelligence_sales_order_status_summary() IS
  'Returns tenant-scoped aggregate sales-order counts by known status for active staff. No row-level/customer/financial data is returned and no write is performed. Unknown status values keep the result PARTIAL.';

-- SOURCE: 20261106200000_product_performance_growth_aggregate.sql
CREATE OR REPLACE FUNCTION public.fetch_product_performance_growth_aggregate(
  p_period_days integer DEFAULT 90,
  p_as_of timestamptz DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_now timestamptz:=pg_catalog.clock_timestamp();
  v_as_of timestamptz:=coalesce(p_as_of,pg_catalog.clock_timestamp());
  v_as_of_date date;
  v_current_from date;
  v_baseline_from date;
  v_current_period jsonb;
  v_baseline_period jsonb;
  v_total_count integer:=0;
  v_returned_count integer:=0;
  v_uncomparable_unit_count integer:=0;
  v_rows jsonb:='[]'::jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff()
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.organization_id=v_org
          AND p.auth_user_id=auth.uid() AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active same-organization staff permission required for product performance analytics';
  END IF;

  IF p_period_days NOT IN (30,60,90,180,365) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='product performance period must be 30, 60, 90, 180 or 365 days';
  END IF;

  IF v_as_of IS NULL OR v_as_of>v_now+interval '5 minutes'
     OR v_as_of<v_now-interval '5 minutes' THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='product performance as-of time must represent the current snapshot';
  END IF;

  v_as_of_date:=(v_as_of AT TIME ZONE 'UTC')::date;
  v_current_from:=v_as_of_date-(p_period_days-1);
  v_baseline_from:=v_current_from-p_period_days;
  v_current_period:=pg_catalog.jsonb_build_object(
    'from',v_current_from::text,'to',v_as_of_date::text
  );
  v_baseline_period:=pg_catalog.jsonb_build_object(
    'from',v_baseline_from::text,'to',(v_current_from-1)::text
  );

  WITH product_unit_facts AS (
    SELECT
      p.id AS product_id,
      p.name AS product_name,
      pg_catalog.btrim(p.unit) AS product_unit,
      pg_catalog.btrim(oi.unit) AS order_unit,
      coalesce(
        pg_catalog.sum(oi.quantity) FILTER (
          WHERE o.created_at >= (v_current_from::timestamp AT TIME ZONE 'UTC')
            AND o.created_at < ((v_as_of_date+1)::timestamp AT TIME ZONE 'UTC')
            AND o.created_at<=v_as_of
        ),0
      )::numeric AS current_quantity,
      coalesce(
        pg_catalog.count(DISTINCT o.id) FILTER (
          WHERE o.created_at >= (v_current_from::timestamp AT TIME ZONE 'UTC')
            AND o.created_at < ((v_as_of_date+1)::timestamp AT TIME ZONE 'UTC')
            AND o.created_at<=v_as_of
        ),0
      )::integer AS current_order_count,
      coalesce(
        pg_catalog.sum(oi.quantity) FILTER (
          WHERE o.created_at >= (v_baseline_from::timestamp AT TIME ZONE 'UTC')
            AND o.created_at < (v_current_from::timestamp AT TIME ZONE 'UTC')
        ),0
      )::numeric AS baseline_quantity,
      coalesce(
        pg_catalog.count(DISTINCT o.id) FILTER (
          WHERE o.created_at >= (v_baseline_from::timestamp AT TIME ZONE 'UTC')
            AND o.created_at < (v_current_from::timestamp AT TIME ZONE 'UTC')
        ),0
      )::integer AS baseline_order_count
    FROM public.order_items oi
    JOIN public.orders o
      ON o.id=oi.order_id
     AND o.organization_id=v_org
     AND o.created_at >= (v_baseline_from::timestamp AT TIME ZONE 'UTC')
     AND o.created_at < ((v_as_of_date+1)::timestamp AT TIME ZONE 'UTC')
     AND o.created_at<=v_as_of
     AND o.status IN ('confirmed','processing','shipped','delivered')
    JOIN public.products p
      ON p.id=oi.product_id
     AND p.organization_id=v_org
     AND p.status='active'
    WHERE oi.product_id IS NOT NULL
      AND oi.quantity>0
      AND pg_catalog.char_length(pg_catalog.btrim(coalesce(oi.unit,''))) BETWEEN 1 AND 80
    GROUP BY p.id,p.name,p.unit,pg_catalog.btrim(oi.unit)
  ),
  product_unit_counts AS (
    SELECT f.product_id,pg_catalog.count(*)::integer AS unit_variant_count
      FROM product_unit_facts f
     GROUP BY f.product_id
  ),
  eligible AS (
    SELECT f.*,
           u.unit_variant_count,
           (u.unit_variant_count=1 AND f.product_unit=f.order_unit) AS unit_comparable,
           'product-performance:'||f.product_id::text||':'||
             pg_catalog.md5(f.order_unit) AS evidence_id
      FROM product_unit_facts f
      JOIN product_unit_counts u ON u.product_id=f.product_id
  )
  SELECT
    pg_catalog.count(*)::integer,
    coalesce(pg_catalog.count(*) FILTER (WHERE NOT e.unit_comparable),0)::integer
    INTO v_total_count,v_uncomparable_unit_count
    FROM eligible e;

  WITH product_unit_facts AS (
    SELECT
      p.id AS product_id,
      p.name AS product_name,
      pg_catalog.btrim(p.unit) AS product_unit,
      pg_catalog.btrim(oi.unit) AS order_unit,
      coalesce(pg_catalog.sum(oi.quantity) FILTER (
        WHERE o.created_at >= (v_current_from::timestamp AT TIME ZONE 'UTC')
          AND o.created_at < ((v_as_of_date+1)::timestamp AT TIME ZONE 'UTC')
          AND o.created_at<=v_as_of
      ),0)::numeric AS current_quantity,
      coalesce(pg_catalog.count(DISTINCT o.id) FILTER (
        WHERE o.created_at >= (v_current_from::timestamp AT TIME ZONE 'UTC')
          AND o.created_at < ((v_as_of_date+1)::timestamp AT TIME ZONE 'UTC')
          AND o.created_at<=v_as_of
      ),0)::integer AS current_order_count,
      coalesce(pg_catalog.sum(oi.quantity) FILTER (
        WHERE o.created_at >= (v_baseline_from::timestamp AT TIME ZONE 'UTC')
          AND o.created_at < (v_current_from::timestamp AT TIME ZONE 'UTC')
      ),0)::numeric AS baseline_quantity,
      coalesce(pg_catalog.count(DISTINCT o.id) FILTER (
        WHERE o.created_at >= (v_baseline_from::timestamp AT TIME ZONE 'UTC')
          AND o.created_at < (v_current_from::timestamp AT TIME ZONE 'UTC')
      ),0)::integer AS baseline_order_count
    FROM public.order_items oi
    JOIN public.orders o
      ON o.id=oi.order_id AND o.organization_id=v_org
     AND o.created_at >= (v_baseline_from::timestamp AT TIME ZONE 'UTC')
     AND o.created_at < ((v_as_of_date+1)::timestamp AT TIME ZONE 'UTC')
     AND o.created_at<=v_as_of
     AND o.status IN ('confirmed','processing','shipped','delivered')
    JOIN public.products p
      ON p.id=oi.product_id AND p.organization_id=v_org AND p.status='active'
    WHERE oi.product_id IS NOT NULL AND oi.quantity>0
      AND pg_catalog.char_length(pg_catalog.btrim(coalesce(oi.unit,''))) BETWEEN 1 AND 80
    GROUP BY p.id,p.name,p.unit,pg_catalog.btrim(oi.unit)
  ),
  product_unit_counts AS (
    SELECT f.product_id,pg_catalog.count(*)::integer AS unit_variant_count
      FROM product_unit_facts f GROUP BY f.product_id
  ),
  eligible AS (
    SELECT f.*,
           u.unit_variant_count,
           (u.unit_variant_count=1 AND f.product_unit=f.order_unit) AS unit_comparable,
           'product-performance:'||f.product_id::text||':'||
             pg_catalog.md5(f.order_unit) AS evidence_id
      FROM product_unit_facts f
      JOIN product_unit_counts u ON u.product_id=f.product_id
  )
  SELECT coalesce(pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'evidenceId',e.evidence_id,
      'productRef',e.product_id::text,
      'productLabel',e.product_name,
      'unitOfMeasure',e.order_unit,
      'unitComparable',e.unit_comparable,
      'currentQuantity',e.current_quantity,
      'currentOrderCount',e.current_order_count,
      'baselineQuantity',e.baseline_quantity,
      'baselineOrderCount',e.baseline_order_count
    )
    ORDER BY (e.current_order_count+e.baseline_order_count) DESC,e.product_id,e.order_unit
  ),'[]'::jsonb)
  INTO v_rows
  FROM (
    SELECT * FROM eligible
     ORDER BY (current_order_count+baseline_order_count) DESC,product_id,order_unit
     LIMIT 2000
  ) e;

  v_returned_count:=jsonb_array_length(v_rows);

  RETURN pg_catalog.jsonb_build_object(
    'asOf',v_as_of,
    'period',v_current_period,
    'baselinePeriod',v_baseline_period,
    'status',CASE WHEN v_total_count=0 THEN 'EMPTY'
                  WHEN v_total_count<=2000 AND v_uncomparable_unit_count=0 THEN 'VERIFIED'
                  ELSE 'PARTIAL' END,
    'totalCount',v_total_count,
    'returnedCount',v_returned_count,
    'uncomparableUnitCount',v_uncomparable_unit_count,
    'completePopulation',(v_total_count<=2000 AND v_uncomparable_unit_count=0),
    'products',v_rows,
    'sourceTables',pg_catalog.jsonb_build_array('orders','order_items','products'),
    'sideEffects','NONE'
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_product_performance_growth_aggregate(integer,timestamptz)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_product_performance_growth_aggregate(integer,timestamptz)
  TO authenticated;
COMMENT ON FUNCTION public.fetch_product_performance_growth_aggregate(integer,timestamptz) IS
  'Read-only same-tenant product order-quantity performance for equal-length UTC current/baseline periods. Includes confirmed, processing, shipped and delivered order lines only; returns product reference/label, UOM, quantities and distinct order counts without customer, price or order-level data. Product UOM mismatch or more than 2,000 product/UOM groups marks population PARTIAL.';

-- SOURCE: 20261106210000_business_health_product_revenue_concentration.sql
CREATE OR REPLACE FUNCTION public.fetch_business_health_product_revenue_concentration(
  p_from date,
  p_to date,
  p_as_of timestamptz DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_now timestamptz:=pg_catalog.clock_timestamp();
  v_as_of timestamptz:=coalesce(p_as_of,pg_catalog.clock_timestamp());
  v_invoice_count integer:=0;
  v_invoice_without_lines integer:=0;
  v_currency_count integer:=0;
  v_partial_currency_count integer:=0;
  v_rows jsonb:='[]'::jsonb;
  v_status text;
  v_complete boolean;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.can_manage_finance()
     OR NOT EXISTS(
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.organization_id=v_org
          AND p.auth_user_id=auth.uid() AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active same-organization finance permission required for product revenue concentration';
  END IF;

  IF p_from IS NULL OR p_to IS NULL OR p_from>p_to
     OR p_to-p_from>365 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='business-health product revenue period is invalid or exceeds 366 inclusive days';
  END IF;

  IF v_as_of IS NULL OR v_as_of>v_now+interval '5 minutes'
     OR v_as_of<v_now-interval '5 minutes' THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='business-health product revenue as-of must represent the current snapshot';
  END IF;

  WITH invoice_scope AS (
    SELECT i.id,i.currency,i.issued_at
      FROM public.customer_invoices i
     WHERE i.organization_id=v_org
       AND i.status IN ('issued','partially_paid','paid')
       AND i.issued_at >= (p_from::timestamp AT TIME ZONE 'UTC')
       AND i.issued_at < ((p_to+1)::timestamp AT TIME ZONE 'UTC')
       AND i.issued_at<=v_as_of
  ),
  invoice_lines AS (
    SELECT cii.id AS invoice_item_id,cii.invoice_id,cii.product_id,
           cii.line_total,ins.currency
      FROM public.customer_invoice_items cii
      JOIN invoice_scope ins
        ON ins.id=cii.invoice_id
     WHERE cii.organization_id=v_org
  ),
  credit_rollup AS (
    SELECT il.invoice_item_id,
           coalesce(sum(cmi.credited_subtotal) FILTER (
             WHERE cm.status='posted'
               AND cm.posted_at IS NOT NULL
               AND cm.posted_at<=v_as_of
               AND cm.currency=il.currency
               AND cm.invoice_id=il.invoice_id
               AND cmi.product_id IS NOT DISTINCT FROM il.product_id
           ),0)::numeric AS posted_credited_subtotal,
           count(*) FILTER (
             WHERE cm.status='posted'
               AND cm.posted_at IS NOT NULL
               AND cm.posted_at<=v_as_of
               AND (
                 cm.currency IS DISTINCT FROM il.currency
                 OR cm.invoice_id IS DISTINCT FROM il.invoice_id
                 OR cmi.product_id IS DISTINCT FROM il.product_id
               )
           )::integer AS mismatched_credit_item_count
      FROM invoice_lines il
      LEFT JOIN public.customer_return_credit_memo_items cmi
        ON cmi.invoice_item_id=il.invoice_item_id
       AND cmi.organization_id=v_org
      LEFT JOIN public.customer_return_credit_memos cm
        ON cm.id=cmi.credit_memo_id
       AND cm.organization_id=v_org
     GROUP BY il.invoice_item_id
  ),
  resolved_lines AS (
    SELECT il.invoice_item_id,il.invoice_id,il.currency,il.line_total,
           il.product_id,p.id AS same_tenant_product_id,
           coalesce(cr.posted_credited_subtotal,0)::numeric AS posted_credit,
           coalesce(cr.mismatched_credit_item_count,0)::integer AS mismatched_credit_item_count,
           CASE
             WHEN p.id IS NULL THEN true
             WHEN coalesce(cr.mismatched_credit_item_count,0)>0 THEN true
             WHEN coalesce(cr.posted_credited_subtotal,0)>il.line_total THEN true
             ELSE false
           END AS line_unresolved
      FROM invoice_lines il
      LEFT JOIN public.products p
        ON p.id=il.product_id AND p.organization_id=v_org
      LEFT JOIN credit_rollup cr
        ON cr.invoice_item_id=il.invoice_item_id
  ),
  product_amounts AS (
    SELECT currency,same_tenant_product_id AS product_id,
           sum(line_total-posted_credit)::numeric AS net_line_amount
      FROM resolved_lines
     WHERE same_tenant_product_id IS NOT NULL
       AND NOT line_unresolved
     GROUP BY currency,same_tenant_product_id
  ),
  ranked_products AS (
    SELECT currency,product_id,net_line_amount,
           row_number() OVER(
             PARTITION BY currency
             ORDER BY net_line_amount DESC,product_id
           ) AS product_rank
      FROM product_amounts
  ),
  top_five AS (
    SELECT currency,
           count(*)::integer AS product_count,
           coalesce(sum(net_line_amount),0)::numeric AS total_net_line_amount,
           coalesce(sum(net_line_amount) FILTER (WHERE product_rank<=5),0)::numeric AS top5_net_line_amount
      FROM ranked_products
     GROUP BY currency
  ),
  invoice_line_coverage AS (
    SELECT ins.currency,
           count(DISTINCT ins.id)::integer AS invoice_count,
           count(rl.invoice_item_id)::integer AS invoice_line_count,
           count(*) FILTER (WHERE rl.same_tenant_product_id IS NOT NULL AND NOT rl.line_unresolved)::integer AS mapped_line_count,
           count(*) FILTER (WHERE rl.line_unresolved)::integer AS unmapped_line_count,
           count(*) FILTER (WHERE rl.mismatched_credit_item_count>0 OR rl.posted_credit>rl.line_total)::integer AS invalid_credit_line_count,
           coalesce(sum(rl.line_total) FILTER (WHERE rl.invoice_item_id IS NOT NULL),0)::numeric AS gross_invoice_line_amount,
           count(DISTINCT ins.id) FILTER (WHERE rl.invoice_item_id IS NOT NULL)::integer AS invoices_with_lines
      FROM invoice_scope ins
      LEFT JOIN resolved_lines rl ON rl.invoice_id=ins.id
     GROUP BY ins.currency
  ),
  currency_summary AS (
    SELECT c.currency,c.invoice_count,c.invoice_line_count,c.mapped_line_count,
           c.unmapped_line_count,c.invalid_credit_line_count,
           (c.invoice_count-c.invoices_with_lines)::integer AS invoices_without_lines,
           c.gross_invoice_line_amount,
           coalesce(t.product_count,0)::integer AS product_count,
           CASE
             WHEN c.unmapped_line_count=0 AND c.invalid_credit_line_count=0
              AND c.invoices_without_lines=0 AND c.invoice_line_count>0
              AND coalesce(t.total_net_line_amount,0)>0
             THEN t.total_net_line_amount::numeric
             ELSE NULL
           END AS net_invoice_line_amount,
           CASE
             WHEN c.unmapped_line_count=0 AND c.invalid_credit_line_count=0
              AND c.invoices_without_lines=0 AND c.invoice_line_count>0
              AND coalesce(t.total_net_line_amount,0)>0
             THEN coalesce(t.top5_net_line_amount,0)::numeric
             ELSE NULL
           END AS top5_net_invoice_line_amount,
           CASE
             WHEN c.unmapped_line_count=0 AND c.invalid_credit_line_count=0
              AND c.invoices_without_lines=0 AND c.invoice_line_count>0
              AND coalesce(t.total_net_line_amount,0)>0
             THEN round((coalesce(t.top5_net_line_amount,0)/t.total_net_line_amount)*100,2)
             ELSE NULL
           END AS top5_concentration_percent,
           CASE
             WHEN c.unmapped_line_count>0 OR c.invalid_credit_line_count>0 OR c.invoices_without_lines>0
               OR c.invoice_line_count=0 THEN 'PARTIAL'
             WHEN coalesce(t.total_net_line_amount,0)<=0 THEN 'NEEDS_REVIEW'
             ELSE 'VERIFIED'
           END AS status
      FROM invoice_line_coverage c
      LEFT JOIN top_five t ON t.currency=c.currency
  )
  SELECT
    coalesce(sum(invoice_count),0)::integer,
    coalesce(sum(invoices_without_lines),0)::integer,
    count(*)::integer,
    count(*) FILTER (WHERE status<>'VERIFIED')::integer,
    coalesce(jsonb_agg(
      jsonb_build_object(
        'currency',currency,
        'status',status,
        'invoiceCount',invoice_count,
        'invoiceLineCount',invoice_line_count,
        'productCount',product_count,
        'mappedLineCount',mapped_line_count,
        'unmappedLineCount',unmapped_line_count,
        'invalidCreditLineCount',invalid_credit_line_count,
        'invoicesWithoutLines',invoices_without_lines,
        'grossInvoiceLineAmount',gross_invoice_line_amount,
        'netInvoiceLineAmount',net_invoice_line_amount,
        'top5NetInvoiceLineAmount',top5_net_invoice_line_amount,
        'top5ConcentrationPercent',top5_concentration_percent
      ) ORDER BY currency
    ),'[]'::jsonb)
    INTO v_invoice_count,v_invoice_without_lines,v_currency_count,v_partial_currency_count,v_rows
    FROM currency_summary;

  v_complete:=v_partial_currency_count=0;
  v_status:=CASE
    WHEN v_invoice_count=0 THEN 'EMPTY'
    WHEN v_complete THEN 'VERIFIED'
    ELSE 'PARTIAL'
  END;

  RETURN jsonb_build_object(
    'asOf',v_as_of,
    'period',jsonb_build_object('from',p_from::text,'to',p_to::text),
    'status',v_status,
    'completePopulation',v_complete,
    'invoiceCount',v_invoice_count,
    'invoiceWithoutLinesCount',v_invoice_without_lines,
    'currencyCount',v_currency_count,
    'currencies',v_rows,
    'formulaId','nasr1.invoice-line-product-concentration-net-posted-credit-memos',
    'formulaVersion','1',
    'formulaDescription','sum issued customer_invoice_items.line_total less same-tenant posted customer_return_credit_memo_items.credited_subtotal by currency/product; top-five concentration over net invoiced line value, not tax, payment receipts or accounting profit',
    'sideEffects','NONE'
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_business_health_product_revenue_concentration(date,date,timestamptz)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_business_health_product_revenue_concentration(date,date,timestamptz)
  TO authenticated;
COMMENT ON FUNCTION public.fetch_business_health_product_revenue_concentration(date,date,timestamptz) IS
  'Finance-role-only, same-tenant, currency-separated product concentration of issued invoice-line value net of posted linked return credit memos. Unmapped product lines, inconsistent credit memo links or invoices without lines withhold concentration percentages. No product/customer/order identities are returned and no write occurs.';

-- SOURCE: 20261106210100_customer_account_profile_command.sql
CREATE OR REPLACE FUNCTION public.get_my_customer_account_profile()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer public.customers%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'authenticated customer required';
  END IF;

  SELECT c.* INTO v_customer
  FROM public.customers c
  JOIN public.profiles p ON p.id = c.profile_id
  WHERE c.profile_id = v_profile
    AND p.id = v_profile
    AND p.auth_user_id = auth.uid()
    AND p.is_active = true
    AND p.organization_id = c.organization_id
    AND c.organization_id = public.current_organization_id()
  ORDER BY c.created_at, c.id
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'primary customer account is not linked to this profile';
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'customer_code', v_customer.customer_code,
    'business_name', v_customer.business_name,
    'contact_name', v_customer.contact_name,
    'phone', v_customer.phone,
    'email', v_customer.email,
    'status', v_customer.status,
    'updated_at', v_customer.updated_at
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.update_my_customer_account_profile(
  p_business_name text,
  p_contact_name text,
  p_phone text,
  p_email text,
  p_expected_updated_at timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer public.customers%ROWTYPE;
  v_business_name text := pg_catalog.btrim(coalesce(p_business_name, ''));
  v_contact_name text := pg_catalog.btrim(coalesce(p_contact_name, ''));
  v_phone text := pg_catalog.btrim(coalesce(p_phone, ''));
  v_email text := nullif(pg_catalog.lower(pg_catalog.btrim(coalesce(p_email, ''))), '');
  v_changed_fields text[] := ARRAY[]::text[];
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'authenticated customer required';
  END IF;

  IF pg_catalog.length(v_business_name) NOT BETWEEN 2 AND 200
     OR pg_catalog.length(v_contact_name) NOT BETWEEN 2 AND 120
     OR pg_catalog.length(v_phone) NOT BETWEEN 7 AND 40
     OR pg_catalog.length(coalesce(v_email, '')) > 254
     OR (v_email IS NOT NULL AND v_email !~* '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'business profile fields are invalid or exceed their allowed lengths';
  END IF;

  IF p_expected_updated_at IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'profile revision is required';
  END IF;

  SELECT c.* INTO v_customer
  FROM public.customers c
  JOIN public.profiles p ON p.id = c.profile_id
  WHERE c.profile_id = v_profile
    AND p.id = v_profile
    AND p.auth_user_id = auth.uid()
    AND p.is_active = true
    AND p.organization_id = c.organization_id
    AND c.organization_id = public.current_organization_id()
  ORDER BY c.created_at, c.id
  LIMIT 1
  FOR UPDATE OF c;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'primary customer account is not linked to this profile';
  END IF;

  IF v_customer.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION USING ERRCODE = '40001', MESSAGE = 'customer account changed; reload the profile before saving';
  END IF;

  IF v_customer.business_name IS DISTINCT FROM v_business_name THEN
    v_changed_fields := pg_catalog.array_append(v_changed_fields, 'business_name');
  END IF;
  IF v_customer.contact_name IS DISTINCT FROM v_contact_name THEN
    v_changed_fields := pg_catalog.array_append(v_changed_fields, 'contact_name');
  END IF;
  IF v_customer.phone IS DISTINCT FROM v_phone THEN
    v_changed_fields := pg_catalog.array_append(v_changed_fields, 'phone');
  END IF;
  IF v_customer.email IS DISTINCT FROM v_email THEN
    v_changed_fields := pg_catalog.array_append(v_changed_fields, 'email');
  END IF;

  IF pg_catalog.cardinality(v_changed_fields) > 0 THEN
    UPDATE public.customers
    SET business_name = v_business_name,
        contact_name = v_contact_name,
        phone = v_phone,
        email = v_email,
        updated_at = pg_catalog.now()
    WHERE id = v_customer.id
      AND organization_id = v_customer.organization_id
      AND profile_id = v_profile;

    INSERT INTO public.audit_logs (
      organization_id, actor_id, action, entity_type, entity_id, old_value, new_value, created_at
    ) VALUES (
      v_customer.organization_id,
      v_profile,
      'customer.account_profile.updated',
      'customer',
      v_customer.id,
      pg_catalog.jsonb_build_object('fields_changed', pg_catalog.to_jsonb(v_changed_fields)),
      pg_catalog.jsonb_build_object('fields_changed', pg_catalog.to_jsonb(v_changed_fields)),
      pg_catalog.now()
    );
  END IF;

  RETURN public.get_my_customer_account_profile();
END;
$function$;
REVOKE ALL ON FUNCTION public.get_my_customer_account_profile() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_customer_account_profile() TO authenticated;
REVOKE ALL ON FUNCTION public.update_my_customer_account_profile(text, text, text, text, timestamptz) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_my_customer_account_profile(text, text, text, text, timestamptz) TO authenticated;

-- SOURCE: 20261106220000_business_health_supplier_posted_payable_activity.sql
CREATE OR REPLACE FUNCTION public.fetch_business_health_supplier_posted_payable_activity(
  p_from date,p_to date,p_as_of timestamptz
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_now timestamptz:=pg_catalog.clock_timestamp();
  v_source_entry_count integer:=0;
  v_currency_count integer:=0;
  v_rows jsonb:='[]'::jsonb;
  v_status text;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.can_manage_finance()
     OR NOT EXISTS(SELECT 1 FROM public.profiles p
       WHERE p.id=v_actor AND p.organization_id=v_org
         AND p.auth_user_id=auth.uid() AND p.is_active) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active same-organization finance permission required for supplier payable activity';
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_from>p_to OR p_to-p_from>365 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payable activity period is invalid or exceeds 366 inclusive days';
  END IF;
  IF p_as_of IS NULL OR p_as_of>v_now+interval '5 minutes' OR p_as_of<v_now-interval '5 minutes' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payable activity as-of must represent the current snapshot';
  END IF;

  WITH activity AS MATERIALIZED (
    SELECT e.id AS journal_entry_id,e.entry_date,s.id AS supplier_id,
           posting.source_currency AS currency,
           source_lines.payable_debit AS debit,source_lines.payable_credit AS credit
      FROM public.purchase_receipt_accounting_postings posting
      JOIN public.purchase_receipts r
        ON r.id=posting.receipt_id AND r.organization_id=posting.organization_id
      JOIN public.purchase_orders po
        ON po.id=r.purchase_order_id AND po.organization_id=r.organization_id
      JOIN public.suppliers s
        ON s.id=po.supplier_id AND s.organization_id=po.organization_id
      JOIN public.accounting_journal_entries e
        ON e.id=posting.journal_entry_id AND e.organization_id=posting.organization_id
      JOIN LATERAL (
        SELECT pg_catalog.count(*)::integer AS line_count,
          coalesce(pg_catalog.sum(l.debit),0)::numeric(18,2) AS debit_total,
          coalesce(pg_catalog.sum(l.credit),0)::numeric(18,2) AS credit_total,
          coalesce(pg_catalog.sum(l.debit) FILTER(WHERE l.account_id=posting.payable_account_id),0)::numeric(18,2) AS payable_debit,
          coalesce(pg_catalog.sum(l.credit) FILTER(WHERE l.account_id=posting.payable_account_id),0)::numeric(18,2) AS payable_credit
        FROM public.accounting_journal_lines l
        WHERE l.organization_id=e.organization_id AND l.journal_entry_id=e.id
      ) source_lines ON source_lines.line_count=2
        AND source_lines.debit_total=posting.source_amount
        AND source_lines.credit_total=posting.source_amount
        AND source_lines.payable_debit=0
        AND source_lines.payable_credit=posting.source_amount
      JOIN public.accounting_accounts account
        ON account.id=posting.payable_account_id AND account.organization_id=posting.organization_id
       AND account.is_active AND account.account_type='liability'
     WHERE posting.organization_id=v_org
       AND posting.created_at<=p_as_of
       AND e.status='posted' AND e.posted_at IS NOT NULL AND e.posted_at<=p_as_of
       AND e.source_type='purchase_receipt' AND e.source_reference=r.receipt_number
       AND e.entry_date BETWEEN p_from AND p_to
       AND NOT EXISTS(SELECT 1 FROM public.accounting_journal_reversals reversal
         WHERE reversal.organization_id=v_org
           AND (reversal.original_journal_entry_id=e.id OR reversal.reversal_journal_entry_id=e.id)
           AND reversal.created_at<=p_as_of)

    UNION ALL

    SELECT e.id AS journal_entry_id,e.entry_date,supplier.id AS supplier_id,
           draft.currency,note_lines.payable_debit AS debit,note_lines.payable_credit AS credit
      FROM public.purchase_supplier_credit_note_accounting_drafts draft
      JOIN public.purchase_supplier_credit_notes note
        ON note.id=draft.credit_note_id AND note.organization_id=draft.organization_id
       AND note.actual_amount=draft.actual_amount
       AND note.source_amount=draft.source_amount
       AND note.currency=draft.currency
      JOIN public.purchase_supplier_returns sr
        ON sr.id=draft.supplier_return_id AND sr.organization_id=draft.organization_id
       AND sr.status='posted' AND sr.posted_at IS NOT NULL AND sr.posted_at<=p_as_of
       AND sr.source_receipt_id=draft.source_receipt_id
       AND sr.total_cost=note.source_amount AND sr.currency=note.currency
      JOIN public.purchase_receipts receipt
        ON receipt.id=draft.source_receipt_id AND receipt.organization_id=draft.organization_id
      JOIN public.purchase_orders po
        ON po.id=sr.purchase_order_id AND po.organization_id=sr.organization_id
      JOIN public.suppliers supplier
        ON supplier.id=sr.supplier_id AND supplier.organization_id=sr.organization_id
       AND supplier.id=note.supplier_id
      JOIN public.accounting_journal_entries source_journal
        ON source_journal.id=draft.source_journal_entry_id
       AND source_journal.organization_id=draft.organization_id
       AND source_journal.status='posted' AND source_journal.posted_at IS NOT NULL
       AND source_journal.posted_at<=p_as_of
       AND source_journal.source_type='purchase_receipt'
       AND source_journal.source_reference=receipt.receipt_number
      JOIN public.accounting_journal_entries e
        ON e.id=draft.journal_entry_id AND e.organization_id=draft.organization_id
       AND e.status='posted' AND e.posted_at IS NOT NULL AND e.posted_at<=p_as_of
       AND e.source_type='purchase_supplier_credit_note'
       AND e.source_reference=note.supplier_credit_note_number
      JOIN LATERAL (
        SELECT pg_catalog.count(*)::integer AS line_count,
          coalesce(pg_catalog.sum(l.debit),0)::numeric(18,2) AS debit_total,
          coalesce(pg_catalog.sum(l.credit),0)::numeric(18,2) AS credit_total,
          coalesce(pg_catalog.sum(l.debit) FILTER(WHERE l.account_id=draft.payable_account_id),0)::numeric(18,2) AS payable_debit,
          coalesce(pg_catalog.sum(l.credit) FILTER(WHERE l.account_id=draft.payable_account_id),0)::numeric(18,2) AS payable_credit
        FROM public.accounting_journal_lines l
        WHERE l.organization_id=e.organization_id AND l.journal_entry_id=e.id
      ) note_lines ON note_lines.line_count BETWEEN 2 AND 3
        AND note_lines.debit_total=draft.actual_amount
        AND note_lines.credit_total=draft.actual_amount
        AND note_lines.payable_debit=draft.actual_amount
        AND note_lines.payable_credit=0
      JOIN public.accounting_accounts account
        ON account.id=draft.payable_account_id AND account.organization_id=draft.organization_id
       AND account.is_active AND account.account_type='liability'
     WHERE draft.organization_id=v_org
       AND draft.created_at<=p_as_of AND note.created_at<=p_as_of
       AND note.status='journal_draft_created'
       AND e.entry_date BETWEEN p_from AND p_to
       AND NOT EXISTS(SELECT 1 FROM public.accounting_journal_reversals reversal
         WHERE reversal.organization_id=v_org
           AND (reversal.original_journal_entry_id=source_journal.id
             OR reversal.reversal_journal_entry_id=source_journal.id)
           AND reversal.created_at<=p_as_of)
       AND NOT EXISTS(SELECT 1 FROM public.accounting_journal_reversals reversal
         WHERE reversal.organization_id=v_org
           AND (reversal.original_journal_entry_id=e.id OR reversal.reversal_journal_entry_id=e.id)
           AND reversal.created_at<=p_as_of)
  ),
  supplier_totals AS (
    SELECT supplier_id,currency,pg_catalog.count(*)::integer AS activity_count,
           pg_catalog.sum(debit)::numeric(18,2) AS debit_total,
           pg_catalog.sum(credit)::numeric(18,2) AS credit_total,
           (pg_catalog.sum(credit)-pg_catalog.sum(debit))::numeric(18,2) AS net_credit_movement
      FROM activity GROUP BY supplier_id,currency
  ),
  ranked AS (
    SELECT *,pg_catalog.row_number() OVER(PARTITION BY currency ORDER BY credit_total DESC,supplier_id) AS supplier_rank
      FROM supplier_totals
  ),
  currency_rollup AS (
    SELECT currency,pg_catalog.count(*)::integer AS supplier_count,
           pg_catalog.sum(activity_count)::integer AS source_entry_count,
           pg_catalog.sum(credit_total)::numeric(18,2) AS gross_payable_credit_amount,
           pg_catalog.sum(debit_total)::numeric(18,2) AS posted_supplier_credit_note_debit_amount,
           pg_catalog.sum(net_credit_movement)::numeric(18,2) AS net_payable_movement_amount,
           coalesce(pg_catalog.sum(credit_total) FILTER(WHERE supplier_rank<=5),0)::numeric(18,2) AS top5_gross_payable_credit_amount
      FROM ranked GROUP BY currency
  )
  SELECT coalesce(pg_catalog.sum(source_entry_count),0)::integer,
         pg_catalog.count(*)::integer,
         coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'currency',currency,
           'status',CASE WHEN gross_payable_credit_amount>0 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,
           'supplierCount',supplier_count,
           'sourceEntryCount',source_entry_count,
           'grossPayableCreditAmount',gross_payable_credit_amount,
           'postedSupplierCreditNoteDebitAmount',posted_supplier_credit_note_debit_amount,
           'netPayableMovementAmount',net_payable_movement_amount,
           'top5GrossPayableCreditAmount',CASE WHEN gross_payable_credit_amount>0 THEN top5_gross_payable_credit_amount ELSE 0 END,
           'top5GrossPayableCreditPercent',CASE WHEN gross_payable_credit_amount>0
             THEN pg_catalog.round((top5_gross_payable_credit_amount/gross_payable_credit_amount)*100,2)
             ELSE NULL END
         ) ORDER BY currency),'[]'::jsonb)
    INTO v_source_entry_count,v_currency_count,v_rows
    FROM currency_rollup;

  v_status:=CASE
    WHEN v_source_entry_count=0 THEN 'EMPTY'
    WHEN EXISTS(SELECT 1 FROM pg_catalog.jsonb_array_elements(v_rows) AS result_row(value)
      WHERE result_row.value->>'status'<>'VERIFIED') THEN 'NEEDS_REVIEW'
    ELSE 'VERIFIED' END;

  RETURN pg_catalog.jsonb_build_object(
    'asOf',p_as_of,'period',pg_catalog.jsonb_build_object('from',p_from::text,'to',p_to::text),
    'status',v_status,'completeSourceAggregation',true,
    'sourceEntryCount',v_source_entry_count,'currencyCount',v_currency_count,'currencies',v_rows,
    'activityScope','POSTED_SOURCE_LINKED_RECEIPT_AND_SUPPLIER_CREDIT_NOTE_JOURNALS',
    'formulaId','nasr1.posted-supplier-payable-credit-concentration','formulaVersion','1',
    'formulaDescription','Within each currency, top-five concentration is the five largest supplier gross payable credits from eligible posted, source-linked purchase-receipt journals divided by all such gross payable credits, using journal posted_at up to the captured as-of instant. Posted supplier credit-note payable debits are shown separately and are not netted into the gross-credit concentration. The source excludes draft, reversed-at-as-of and unlinked journals; it does not represent total purchase spend, all supplier invoices, cash settlement or a closing payable balance.',
    'settlementIncluded',false,'sideEffects','NONE'
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_business_health_supplier_posted_payable_activity(date,date,timestamptz) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_business_health_supplier_posted_payable_activity(date,date,timestamptz) TO authenticated;
COMMENT ON FUNCTION public.fetch_business_health_supplier_posted_payable_activity(date,date,timestamptz) IS
  'Finance-only Section 51 read model. Uses exact posted_at and reversal created_at bounds on source-linked supplier receipt/credit-note journals, derives currency-separated gross-credit concentration and separate credit-note debits, and exposes no supplier identities. Does not claim total supplier spend, all supplier invoices, cash settlement or closing AP balance. No writes.';

-- SOURCE: 20261106230000_customer_return_request_customer_cancellation.sql
ALTER TABLE public.customer_return_requests
  ADD COLUMN IF NOT EXISTS customer_cancelled_at timestamptz,
  ADD COLUMN IF NOT EXISTS customer_cancellation_reason text;
CREATE OR REPLACE FUNCTION public.cancel_customer_return_request(
  p_return_request_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_customer public.customers%ROWTYPE;
  v_request public.customer_return_requests%ROWTYPE;
  v_task public.ai_tasks%ROWTYPE;
  v_reason text := pg_catalog.btrim(coalesce(p_reason,''));
  v_now timestamptz := pg_catalog.clock_timestamp();
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor
     AND p.auth_user_id=auth.uid()
     AND p.is_active;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active customer profile required to cancel a return request';
  END IF;

  SELECT c.* INTO v_customer
    FROM public.customers c
   WHERE c.profile_id=v_actor
     AND c.organization_id=v_org
     AND c.status='approved'
   ORDER BY c.created_at,c.id
   LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='approved customer account required to cancel a return request';
  END IF;

  IF p_return_request_id IS NULL
     OR pg_catalog.char_length(v_reason)<3
     OR pg_catalog.char_length(v_reason)>500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='return request ID and a cancellation reason of 3 to 500 characters are required';
  END IF;

  SELECT r.* INTO v_request
    FROM public.customer_return_requests r
   WHERE r.id=p_return_request_id
     AND r.organization_id=v_org
     AND r.customer_id=v_customer.id
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='return request is unavailable for the authenticated customer';
  END IF;

  IF v_request.status='cancelled' THEN
    RETURN pg_catalog.jsonb_build_object(
      'request_id',v_request.id,
      'request_number',v_request.request_number,
      'status',v_request.status,
      'customer_cancelled_at',v_request.customer_cancelled_at,
      'customer_cancellation_reason',v_request.customer_cancellation_reason,
      'idempotent_replay',true
    );
  END IF;

  IF v_request.status<>'submitted' THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='a return request can only be cancelled before review starts';
  END IF;

  -- The request and its management-review task share one source key. Refuse
  -- cancellation once a reviewer has started or completed the linked task.
  SELECT t.* INTO v_task
    FROM public.ai_tasks t
   WHERE t.organization_id=v_org
     AND t.source_event_key='customer-return-review:' || v_request.id::text
   FOR UPDATE;

  IF NOT FOUND OR v_task.status<>'pending' THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='the return review has already started; contact the review team';
  END IF;

  UPDATE public.ai_tasks
     SET status='cancelled',
         completed_at=NULL,
         completed_by=NULL,
         resolution_note='ألغى العميل طلب المرتجع قبل بدء المراجعة: ' || v_reason,
         task_payload=coalesce(task_payload,'{}'::jsonb) || pg_catalog.jsonb_build_object(
           'source_cancellation',
           pg_catalog.jsonb_build_object(
             'source','customer_return_request',
             'reason',v_reason,
             'cancelled_at',v_now,
             'cancelled_by',v_actor
           )
         ),
         updated_at=v_now
   WHERE id=v_task.id
     AND organization_id=v_org
     AND status='pending';

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='40001',
      MESSAGE='the review task changed while the cancellation was being processed';
  END IF;

  UPDATE public.customer_return_requests
     SET status='cancelled',
         customer_cancelled_at=v_now,
         customer_cancellation_reason=v_reason,
         updated_at=v_now
   WHERE id=v_request.id
     AND organization_id=v_org
     AND customer_id=v_customer.id
     AND status='submitted'
   RETURNING * INTO v_request;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='40001',
      MESSAGE='the return request changed while cancellation was being processed';
  END IF;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  )
  VALUES(
    v_org,v_actor,'customer_return.cancelled','customer_return_request',v_request.id,
    pg_catalog.jsonb_build_object('status','submitted'),
    pg_catalog.jsonb_build_object(
      'request_number',v_request.request_number,
      'order_id',v_request.order_id,
      'status','cancelled',
      'reason',v_reason,
      'cancelled_at',v_now,
      'review_task_id',v_task.id
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'request_id',v_request.id,
    'request_number',v_request.request_number,
    'status',v_request.status,
    'customer_cancelled_at',v_request.customer_cancelled_at,
    'customer_cancellation_reason',v_request.customer_cancellation_reason,
    'idempotent_replay',false
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.list_my_customer_return_requests(p_order_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_customer public.customers%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_requests jsonb;
  v_returnable_items jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor
     AND p.auth_user_id=auth.uid()
     AND p.is_active;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active customer profile required to read return requests';
  END IF;

  SELECT c.* INTO v_customer
    FROM public.customers c
   WHERE c.profile_id=v_actor
     AND c.organization_id=v_org
     AND c.status='approved'
   ORDER BY c.created_at,c.id
   LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='approved customer account required to read return requests';
  END IF;

  SELECT o.* INTO v_order
    FROM public.orders o
   WHERE o.id=p_order_id
     AND o.organization_id=v_org
     AND o.customer_id=v_customer.id;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='order not found for the authenticated customer and organization';
  END IF;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id',r.id,
        'request_number',r.request_number,
        'status',r.status,
        'reason',r.reason,
        'notes',r.notes,
        'review_note',r.review_note,
        'customer_cancelled_at',r.customer_cancelled_at,
        'customer_cancellation_reason',r.customer_cancellation_reason,
        'created_at',r.created_at,
        'items',coalesce((
          SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
            'order_item_id',ri.order_item_id,
            'item_code',ri.item_code_snapshot,
            'product_name',ri.product_name_snapshot,
            'unit',ri.unit_snapshot,
            'requested_quantity',ri.requested_quantity
          ) ORDER BY ri.created_at,ri.id)
            FROM public.customer_return_request_items ri
           WHERE ri.return_request_id=r.id
             AND ri.organization_id=v_org
        ),'[]'::jsonb)
      ) ORDER BY r.created_at DESC,r.id DESC
    ),'[]'::jsonb
  )
  INTO v_requests
  FROM public.customer_return_requests r
  WHERE r.organization_id=v_org
    AND r.customer_id=v_customer.id
    AND r.order_id=v_order.id;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'order_item_id',oi.id,
        'item_code',oi.item_code,
        'product_name',oi.product_name_snapshot,
        'unit',oi.unit_snapshot,
        'ordered_quantity',coalesce(oi.approved_quantity,oi.quantity),
        'already_requested_quantity',coalesce(requested.total_quantity,0),
        'remaining_quantity',CASE WHEN v_order.status='delivered'
          THEN greatest(coalesce(oi.approved_quantity,oi.quantity)-coalesce(requested.total_quantity,0),0)
          ELSE 0 END
      ) ORDER BY oi.created_at,oi.id
    ),'[]'::jsonb
  )
  INTO v_returnable_items
  FROM public.order_items oi
  LEFT JOIN LATERAL (
    SELECT coalesce(sum(ri.requested_quantity),0)::numeric(15,3) AS total_quantity
      FROM public.customer_return_request_items ri
      JOIN public.customer_return_requests rr ON rr.id=ri.return_request_id
     WHERE ri.order_item_id=oi.id
       AND rr.organization_id=v_org
       AND rr.status IN ('submitted','under_review','approved','received','closed')
  ) requested ON true
  WHERE oi.order_id=v_order.id;

  RETURN pg_catalog.jsonb_build_object(
    'order_status',v_order.status,
    'requests',v_requests,
    'returnable_items',v_returnable_items
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.cancel_customer_return_request(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.cancel_customer_return_request(uuid,text) TO authenticated;
REVOKE ALL ON FUNCTION public.list_my_customer_return_requests(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.list_my_customer_return_requests(uuid) TO authenticated;
COMMENT ON FUNCTION public.cancel_customer_return_request(uuid,text) IS
  'Customer-owned cancellation of a submitted return request before review starts; atomically cancels its pending management task and records a same-tenant audit event. No stock, invoice, credit memo or refund mutation.';
COMMENT ON FUNCTION public.list_my_customer_return_requests(uuid) IS
  'Customer-owned same-tenant return history and returnable quantities; includes customer cancellation time/reason and excludes cancelled quantities from the reserved return request total.';

-- SOURCE: 20261106230100_customer_returned_order_amendments.sql
CREATE TABLE public.customer_order_amendments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE RESTRICT,
  submitted_by_profile uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  idempotency_key text NOT NULL,
  note text,
  status text NOT NULL DEFAULT 'pending_review'
    CHECK (status IN ('pending_review','approved','rejected')),
  line_count integer NOT NULL CHECK (line_count BETWEEN 1 AND 500),
  reviewed_by_profile uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  reviewed_at timestamptz,
  review_note text,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  updated_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT customer_order_amendment_idempotency_key_check
    CHECK (idempotency_key ~ '^[A-Za-z0-9_-]{16,128}$'),
  CONSTRAINT customer_order_amendment_note_length_check
    CHECK (note IS NULL OR pg_catalog.char_length(note) <= 1000),
  CONSTRAINT customer_order_amendment_review_note_length_check
    CHECK (review_note IS NULL OR pg_catalog.char_length(review_note) <= 1000)
);
GRANT ALL ON TABLE public."customer_order_amendments" TO service_role;
CREATE UNIQUE INDEX customer_order_amendments_one_pending_per_order
  ON public.customer_order_amendments(order_id)
  WHERE status='pending_review';
CREATE UNIQUE INDEX customer_order_amendments_idempotency_uq
  ON public.customer_order_amendments(organization_id,submitted_by_profile,idempotency_key);
CREATE INDEX customer_order_amendments_customer_history_idx
  ON public.customer_order_amendments(customer_id,created_at DESC);
ALTER TABLE public.customer_order_amendments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_order_amendments FROM PUBLIC,anon,authenticated;
GRANT SELECT ON TABLE public.customer_order_amendments TO authenticated;
CREATE POLICY customer_order_amendments_select_own_or_staff
  ON public.customer_order_amendments
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.customers c
      JOIN public.profiles p ON p.id=c.profile_id
      WHERE c.id=customer_order_amendments.customer_id
        AND c.organization_id=customer_order_amendments.organization_id
        AND p.id=public.current_profile_id()
        AND p.auth_user_id=auth.uid()
        AND p.is_active
    )
    OR EXISTS (
      SELECT 1
      FROM public.profiles p
      JOIN public.user_roles r ON r.profile_id=p.id
      WHERE p.id=public.current_profile_id()
        AND p.auth_user_id=auth.uid()
        AND p.is_active
        AND p.organization_id=customer_order_amendments.organization_id
        AND r.role IN ('admin','manager','staff')
    )
  );
CREATE OR REPLACE FUNCTION public.submit_customer_order_amendment(
  p_order_id uuid,
  p_lines jsonb,
  p_note text DEFAULT NULL,
  p_idempotency_key text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_customer_id uuid;
  v_order public.orders%ROWTYPE;
  v_amendment public.customer_order_amendments%ROWTYPE;
  v_active public.customer_order_amendments%ROWTYPE;
  v_line jsonb;
  v_item public.order_items%ROWTYPE;
  v_item_id uuid;
  v_quantity numeric(15,3);
  v_current_quantity numeric(15,3);
  v_current_price numeric(15,2);
  v_line_count integer;
  v_existing_count integer;
  v_seen_ids uuid[] := ARRAY[]::uuid[];
  v_changed boolean := false;
  v_note text := nullif(pg_catalog.btrim(coalesce(p_note,'')),'');
  v_key text := pg_catalog.btrim(coalesce(p_idempotency_key,''));
BEGIN
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='حساب عميل نشط مطلوب لتقديم تعديل الطلب';
  END IF;
  IF v_note IS NOT NULL AND pg_catalog.char_length(v_note)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='ملاحظة التعديل تتجاوز 1000 حرف';
  END IF;
  IF v_key !~ '^[A-Za-z0-9_-]{16,128}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='مفتاح منع تكرار الإرسال غير صالح';
  END IF;
  IF p_lines IS NULL OR pg_catalog.jsonb_typeof(p_lines)<>'array'
     OR pg_catalog.jsonb_array_length(p_lines)<1 OR pg_catalog.jsonb_array_length(p_lines)>500 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='قائمة كميات التعديل غير صالحة';
  END IF;

  SELECT c.id INTO v_customer_id
  FROM public.customers c
  WHERE c.profile_id=v_actor AND c.organization_id=v_org
  ORDER BY c.created_at DESC
  LIMIT 1
  FOR UPDATE;
  IF v_customer_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='الحساب غير مرتبط بملف عميل رئيسي';
  END IF;

  SELECT o.* INTO v_order
  FROM public.orders o
  WHERE o.id=p_order_id
    AND o.organization_id=v_org
    AND o.customer_id=v_customer_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='الطلب غير موجود ضمن حساب العميل الحالي';
  END IF;

  SELECT a.* INTO v_amendment
  FROM public.customer_order_amendments a
  WHERE a.organization_id=v_org
    AND a.submitted_by_profile=v_actor
    AND a.idempotency_key=v_key;
  IF FOUND THEN
    IF v_amendment.order_id<>v_order.id THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='مفتاح الإرسال مستخدم لطلب آخر';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'amendment_id',v_amendment.id,'order_id',v_order.id,
      'status',v_amendment.status,'line_count',v_amendment.line_count,
      'submitted_at',v_amendment.created_at,'replayed',true
    );
  END IF;

  IF v_order.status NOT IN ('returned','needs_customer_amendment','returned_for_adjustment') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='يمكن تعديل الطلب فقط بعد إعادته من الإدارة وقبل اعتماده';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.inventory_movements im
    WHERE im.reference_type='order' AND im.reference_id=v_order.id
      AND im.movement_type IN ('reserve','sale')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='لا يمكن تعديل طلب سبق أن حجز أو صرف مخزونه؛ استخدم مسار المرتجعات المعتمد';
  END IF;

  SELECT a.* INTO v_active
  FROM public.customer_order_amendments a
  WHERE a.order_id=v_order.id AND a.status='pending_review'
  FOR UPDATE;
  IF FOUND THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='يوجد تعديل عميل قيد المراجعة بالفعل';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.order_items oi
    WHERE oi.order_id=v_order.id
      AND (oi.proposed_quantity IS NOT NULL OR oi.proposed_unit_price IS NOT NULL)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='توجد مسودة مراجعة أخرى على الطلب؛ لا يمكن استبدالها من حساب العميل';
  END IF;

  SELECT count(*)::integer INTO v_existing_count
  FROM public.order_items oi WHERE oi.order_id=v_order.id;
  v_line_count := pg_catalog.jsonb_array_length(p_lines);
  IF v_existing_count<1 OR v_existing_count<>v_line_count THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='يجب إعادة إرسال جميع بنود الطلب دون حذف أو إضافة';
  END IF;

  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_lines)
  LOOP
    IF pg_catalog.jsonb_typeof(v_line)<>'object'
       OR NOT (v_line ? 'item_id')
       OR NOT (v_line ? 'quantity') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='كل بند يجب أن يحتوي على معرف البند والكمية فقط';
    END IF;
    IF EXISTS (
      SELECT 1
      FROM pg_catalog.jsonb_object_keys(v_line) AS key_row(key)
      WHERE key_row.key NOT IN ('item_id','quantity')
    ) THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='لا يسمح بإرسال سعر أو حالة أو قيمة مالية ضمن تعديل العميل';
    END IF;
    IF coalesce(v_line->>'item_id','') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
       OR coalesce(v_line->>'quantity','') !~ '^[0-9]+([.][0-9]{1,3})?$' THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='معرف البند أو الكمية غير صالح';
    END IF;

    v_item_id := (v_line->>'item_id')::uuid;
    IF v_item_id = ANY(v_seen_ids) THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='لا يسمح بتكرار بند الطلب';
    END IF;
    v_seen_ids := pg_catalog.array_append(v_seen_ids,v_item_id);
    v_quantity := (v_line->>'quantity')::numeric(15,3);
    IF v_quantity<=0 OR v_quantity>10000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='يجب أن تكون كل كمية أكبر من صفر ولا تتجاوز 10000';
    END IF;

    SELECT oi.* INTO v_item
    FROM public.order_items oi
    WHERE oi.id=v_item_id AND oi.order_id=v_order.id
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='بند مرسل لا ينتمي إلى الطلب الحالي';
    END IF;

    v_current_quantity := coalesce(v_item.approved_quantity,v_item.quantity);
    v_current_price := coalesce(v_item.approved_unit_price,v_item.unit_price_snapshot);
    IF v_current_price IS NULL OR v_current_price<0 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='لا يمكن تثبيت السعر الحالي لهذا البند؛ اطلب مراجعة الإدارة';
    END IF;
    IF v_quantity IS DISTINCT FROM v_current_quantity THEN
      v_changed := true;
    END IF;

    UPDATE public.order_items
    SET proposed_quantity=v_quantity,
        proposed_unit_price=round(v_current_price,2),
        proposed_price_reason=NULL
    WHERE id=v_item.id AND order_id=v_order.id;
  END LOOP;

  IF NOT v_changed THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='لم تتغير أي كمية؛ عدّل كمية بند واحد على الأقل قبل الإرسال';
  END IF;

  INSERT INTO public.customer_order_amendments(
    organization_id,order_id,customer_id,submitted_by_profile,idempotency_key,note,status,line_count
  ) VALUES (
    v_org,v_order.id,v_customer_id,v_actor,v_key,v_note,'pending_review',v_line_count
  )
  RETURNING * INTO v_amendment;

  UPDATE public.orders
  SET quantity_review_required=true,updated_at=pg_catalog.now()
  WHERE id=v_order.id AND organization_id=v_org;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
  VALUES(
    v_org,v_actor,'order.customer_amendment.submitted','order',v_order.id,
    pg_catalog.jsonb_build_object(
      'amendment_id',v_amendment.id,'line_count',v_line_count,'status','pending_review'
    )
  );

  INSERT INTO public.notifications(
    organization_id,profile_id,title,body,type,is_read,dedupe_key,entity_type,entity_id
  )
  SELECT
    v_org,p.id,
    'تعديل عميل على الطلب '||coalesce(v_order.order_number::text,v_order.id::text),
    'قدّم العميل تعديلًا على كميات الطلب. افتح سجل الطلب لمراجعته واعتماده.',
    'info',false,
    'order-amendment:'||v_amendment.id::text||':'||p.id::text,
    'order',v_order.id
  FROM public.profiles p
  JOIN public.user_roles r ON r.profile_id=p.id
  WHERE p.organization_id=v_org AND p.is_active AND p.auth_user_id IS NOT NULL
    AND r.role IN ('admin','manager','staff')
  ON CONFLICT (organization_id,dedupe_key)
    WHERE dedupe_key IS NOT NULL
  DO NOTHING;

  RETURN pg_catalog.jsonb_build_object(
    'amendment_id',v_amendment.id,'order_id',v_order.id,
    'status','pending_review','line_count',v_line_count,
    'submitted_at',v_amendment.created_at,'replayed',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.submit_customer_order_amendment(uuid,jsonb,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.submit_customer_order_amendment(uuid,jsonb,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.guard_order_confirmation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_customer public.customers%ROWTYPE;
  v_has_reservation boolean;
BEGIN
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN RETURN NEW; END IF;

  IF OLD.status IN ('delivered','cancelled') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='delivered and cancelled orders are terminal; use a documented return/reopen process';
  END IF;

  IF OLD.status IN ('returned','needs_customer_amendment','returned_for_adjustment')
     AND (
       NEW.status<>'confirmed'
       OR NOT EXISTS (
         SELECT 1 FROM public.customer_order_amendments a
         WHERE a.order_id=OLD.id
           AND a.organization_id=NEW.organization_id
           AND a.status='pending_review'
       )
       OR EXISTS (
         SELECT 1 FROM public.inventory_movements im
         WHERE im.reference_type='order' AND im.reference_id=OLD.id
           AND im.movement_type IN ('reserve','sale')
       )
     ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='لا يسمح باعتماد الطلب المعاد إلا بعد وجود تعديل عميل صالح وقبل أي حجز أو صرف مخزني';
  END IF;

  SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_actor AND p.is_active;
  IF NOT public.is_staff() OR v_org IS NULL OR v_org<>NEW.organization_id THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff from the order organization is required to change order status';
  END IF;

  IF NEW.status='confirmed' THEN
    IF OLD.status NOT IN ('pending','draft','returned','needs_customer_amendment','returned_for_adjustment') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only draft or pending orders can be confirmed';
    END IF;
    SELECT c.* INTO v_customer FROM public.customers c
     WHERE c.id=NEW.customer_id AND c.organization_id=NEW.organization_id
     FOR UPDATE;
    IF NOT FOUND OR v_customer.status<>'approved' THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer account must be approved before order confirmation';
    END IF;
    IF NEW.payment_terms='credit' AND (
      coalesce(v_customer.credit_limit,0)<=0 OR
      coalesce(v_customer.current_balance,0)+NEW.total_amount>v_customer.credit_limit
    ) THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='order exceeds the available approved credit limit';
    END IF;
    PERFORM public.reserve_order_inventory(NEW.id);

  ELSIF NEW.status='processing' THEN
    IF OLD.status<>'confirmed' THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only confirmed orders can enter processing';
    END IF;
    SELECT EXISTS (
      SELECT 1 FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=NEW.id AND im.movement_type='reserve'
    ) INTO v_has_reservation;
    IF NOT v_has_reservation THEN PERFORM public.reserve_order_inventory(NEW.id); END IF;

  ELSIF NEW.status='shipped' THEN
    IF OLD.status NOT IN ('confirmed','processing') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only confirmed or processing orders can be shipped';
    END IF;
    SELECT EXISTS (
      SELECT 1 FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=NEW.id AND im.movement_type='reserve'
    ) INTO v_has_reservation;
    IF NOT v_has_reservation THEN PERFORM public.reserve_order_inventory(NEW.id); END IF;

  ELSIF NEW.status='delivered' THEN
    IF OLD.status NOT IN ('confirmed','processing','shipped') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only confirmed, processing, or shipped orders can be delivered';
    END IF;
    SELECT EXISTS (
      SELECT 1 FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=NEW.id AND im.movement_type='reserve'
    ) INTO v_has_reservation;
    IF NOT v_has_reservation THEN PERFORM public.reserve_order_inventory(NEW.id); END IF;

  ELSIF NEW.status='cancelled' THEN
    IF OLD.status NOT IN ('draft','pending','confirmed','processing') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='a shipped order cannot be cancelled without a documented return process';
    END IF;

  ELSIF NEW.status='pending' THEN
    IF OLD.status<>'draft' THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only draft orders can become pending';
    END IF;

  ELSE
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='unsupported order status transition';
  END IF;

  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.guard_order_confirmation() FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.review_order_lines(
  p_order_id uuid,
  p_lines jsonb,
  p_action text,
  p_customer_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_order public.orders%ROWTYPE;
  v_item public.order_items%ROWTYPE;
  v_line jsonb;
  v_line_id uuid;
  v_quantity numeric(15,3);
  v_price numeric(15,2);
  v_reason text;
  v_changed boolean;
  v_adjusted boolean := false;
  v_changed_lines integer := 0;
  v_total numeric(15,2);
  v_total_items integer;
  v_submitted integer := 0;
  v_existing integer := 0;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='إذن مراجعة الطلب مطلوب';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='المؤسسة المرتبطة بالحساب غير صالحة';
  END IF;
  IF p_action NOT IN ('stage','approve','discard') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='إجراء مراجعة الطلب غير صالح';
  END IF;
  IF p_lines IS NULL OR jsonb_typeof(p_lines)<>'array' OR jsonb_array_length(p_lines)>500 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='قائمة بنود المراجعة غير صالحة';
  END IF;
  IF coalesce(p_customer_note,'')<>'' AND length(p_customer_note)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='ملاحظة العميل تتجاوز الحد المسموح';
  END IF;

  SELECT o.* INTO v_order
    FROM public.orders o
   WHERE o.id=p_order_id AND o.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='الطلب غير موجود في المؤسسة الحالية'; END IF;
  IF v_order.status NOT IN ('pending','draft','returned','needs_customer_amendment','returned_for_adjustment') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='مراجعة الكميات مسموحة قبل تأكيد الطلب فقط';
  END IF;
  IF v_order.status IN ('returned','needs_customer_amendment','returned_for_adjustment') AND NOT EXISTS (
    SELECT 1 FROM public.customer_order_amendments a
    WHERE a.order_id=v_order.id AND a.organization_id=v_org AND a.status='pending_review'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='لا توجد مطالبة تعديل عميل مفتوحة لهذا الطلب';
  END IF;
  IF p_action='discard' THEN
    IF v_order.status IN ('returned','needs_customer_amendment','returned_for_adjustment') THEN
      UPDATE public.customer_order_amendments
         SET status='rejected',
             reviewed_by_profile=v_actor,
             reviewed_at=pg_catalog.now(),
             review_note=nullif(left(btrim(coalesce(p_customer_note,'')),1000),''),
             updated_at=pg_catalog.now()
       WHERE order_id=v_order.id AND organization_id=v_org AND status='pending_review';
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='تعذر رفض التعديل؛ لم تعد هناك مطالبة مفتوحة';
      END IF;
    END IF;
    UPDATE public.order_items
       SET proposed_quantity=NULL,proposed_unit_price=NULL,proposed_price_reason=NULL
     WHERE order_id=v_order.id;
    UPDATE public.orders SET quantity_review_required=false,updated_at=pg_catalog.now() WHERE id=v_order.id;
    INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
    VALUES(
      v_org,v_actor,
      CASE WHEN v_order.status IN ('returned','needs_customer_amendment','returned_for_adjustment')
        THEN 'order.customer_amendment.rejected' ELSE 'order.review.discarded' END,
      'order',v_order.id,
      pg_catalog.jsonb_build_object(
        'order_id',v_order.id,
        'amendment_status',CASE WHEN v_order.status IN ('returned','needs_customer_amendment','returned_for_adjustment') THEN 'rejected' ELSE NULL END
      )
    );
    RETURN pg_catalog.jsonb_build_object(
      'order_id',v_order.id,'action','discard','quantity_review_required',false,
      'amendment_status',CASE WHEN v_order.status IN ('returned','needs_customer_amendment','returned_for_adjustment') THEN 'rejected' ELSE NULL END
    );
  END IF;

  SELECT count(*)::integer INTO v_existing FROM public.order_items oi WHERE oi.order_id=v_order.id;
  SELECT count(*)::integer INTO v_submitted
    FROM (
      SELECT value->>'item_id' AS item_id
        FROM jsonb_array_elements(p_lines)
    ) lines
   WHERE item_id IS NOT NULL;
  IF v_existing=0 OR v_submitted<>v_existing OR EXISTS (
    SELECT 1 FROM (
      SELECT value->>'item_id' AS item_id,count(*) AS duplicates
        FROM jsonb_array_elements(p_lines)
       GROUP BY value->>'item_id'
    ) lines
     WHERE item_id IS NULL OR duplicates<>1
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='يجب إرسال كل بند من بنود الطلب مرة واحدة دون تكرار';
  END IF;

  FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines)
  LOOP
    IF coalesce(v_line->>'quantity','') !~ '^[0-9]+([.][0-9]{1,3})?$'
       OR coalesce(v_line->>'unit_price','') !~ '^[0-9]+([.][0-9]{1,2})?$' THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='الكمية أو السعر المقترح غير صالح';
    END IF;
    v_line_id:=(v_line->>'item_id')::uuid;
    v_quantity:=(v_line->>'quantity')::numeric;
    v_price:=(v_line->>'unit_price')::numeric;
    v_reason:=nullif(left(btrim(coalesce(v_line->>'price_reason','')),500),'');
    IF v_quantity<=0 OR v_quantity>10000 OR v_price<0 OR v_price>=1000000000000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='الكمية أو السعر خارج الحدود المسموحة';
    END IF;
    SELECT oi.* INTO v_item FROM public.order_items oi
     WHERE oi.id=v_line_id AND oi.order_id=v_order.id
     FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='بند لا يتبع هذا الطلب'; END IF;
    IF round(v_price,2) IS DISTINCT FROM round(coalesce(v_item.unit_price_snapshot,0),2) AND v_reason IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='سبب تعديل السعر مطلوب عند تغييره';
    END IF;
  END LOOP;

  IF p_action='stage' THEN
    FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines)
    LOOP
      v_line_id:=(v_line->>'item_id')::uuid;
      v_quantity:=(v_line->>'quantity')::numeric;
      v_price:=(v_line->>'unit_price')::numeric;
      v_reason:=nullif(left(btrim(coalesce(v_line->>'price_reason','')),500),'');
      UPDATE public.order_items
         SET proposed_quantity=v_quantity,
             proposed_unit_price=round(v_price,2),
             proposed_price_reason=CASE WHEN round(v_price,2) IS DISTINCT FROM (SELECT oi.unit_price_snapshot FROM public.order_items oi WHERE oi.id=v_line_id) THEN v_reason ELSE NULL END
       WHERE id=v_line_id AND order_id=v_order.id;
    END LOOP;
    SELECT EXISTS (
      SELECT 1 FROM public.order_items oi
       WHERE oi.order_id=v_order.id
         AND (
           oi.proposed_quantity IS DISTINCT FROM coalesce(oi.approved_quantity,oi.quantity)
           OR oi.proposed_unit_price IS DISTINCT FROM coalesce(oi.approved_unit_price,oi.unit_price_snapshot)
         )
    ) INTO v_changed;
    UPDATE public.orders SET quantity_review_required=v_changed,updated_at=pg_catalog.now() WHERE id=v_order.id;
    INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
    VALUES(v_org,v_actor,'order.review.staged','order',v_order.id,
      jsonb_build_object('line_count',v_submitted,'quantity_review_required',v_changed));
    RETURN jsonb_build_object('order_id',v_order.id,'action','stage','quantity_review_required',v_changed,'line_count',v_submitted);
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.order_items oi
     WHERE oi.order_id=v_order.id
       AND (oi.proposed_quantity IS NULL OR oi.proposed_unit_price IS NULL)
  ) THEN
    -- The final command must carry the complete, current review grid; staging is an explicit step.
    FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines)
    LOOP
      v_line_id:=(v_line->>'item_id')::uuid;
      v_quantity:=(v_line->>'quantity')::numeric;
      v_price:=(v_line->>'unit_price')::numeric;
      v_reason:=nullif(left(btrim(coalesce(v_line->>'price_reason','')),500),'');
      UPDATE public.order_items
         SET proposed_quantity=v_quantity,
             proposed_unit_price=round(v_price,2),
             proposed_price_reason=CASE WHEN round(v_price,2) IS DISTINCT FROM (SELECT oi.unit_price_snapshot FROM public.order_items oi WHERE oi.id=v_line_id) THEN v_reason ELSE NULL END
       WHERE id=v_line_id AND order_id=v_order.id;
    END LOOP;
  ELSE
    -- Use the exact submitted grid to prevent approving stale or partial edits.
    IF EXISTS (
      SELECT 1 FROM jsonb_array_elements(p_lines) l
      JOIN public.order_items oi ON oi.id=(l.value->>'item_id')::uuid AND oi.order_id=v_order.id
      WHERE (l.value->>'quantity')::numeric IS DISTINCT FROM oi.proposed_quantity
         OR (l.value->>'unit_price')::numeric IS DISTINCT FROM oi.proposed_unit_price
    ) THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='تغيرت مسودة الكميات؛ احفظ المسودة الحالية ثم أعد الاعتماد';
    END IF;
  END IF;

  FOR v_item IN SELECT oi.* FROM public.order_items oi WHERE oi.order_id=v_order.id ORDER BY oi.id FOR UPDATE
  LOOP
    IF v_item.proposed_quantity IS NULL OR v_item.proposed_unit_price IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='كل الكميات والأسعار يجب أن تكون محددة قبل الاعتماد';
    END IF;
    v_changed := v_item.proposed_quantity IS DISTINCT FROM coalesce(v_item.requested_quantity,v_item.quantity)
      OR v_item.proposed_unit_price IS DISTINCT FROM coalesce(v_item.unit_price_snapshot,v_item.proposed_unit_price);
    IF v_changed THEN
      v_adjusted:=true;
      v_changed_lines:=v_changed_lines+1;
    END IF;
    UPDATE public.order_items
       SET quantity=v_item.proposed_quantity,
           approved_quantity=v_item.proposed_quantity,
           approved_unit_price=v_item.proposed_unit_price,
           unit_price_snapshot=v_item.proposed_unit_price,
           line_total=round(v_item.proposed_quantity*v_item.proposed_unit_price,2),
           price_override_reason=v_item.proposed_price_reason,
           adjusted_by=CASE WHEN v_changed THEN v_actor ELSE adjusted_by END,
           adjusted_at=CASE WHEN v_changed THEN pg_catalog.now() ELSE adjusted_at END,
           proposed_quantity=NULL,proposed_unit_price=NULL,proposed_price_reason=NULL
     WHERE id=v_item.id;
  END LOOP;

  SELECT coalesce(sum(oi.line_total),0)::numeric(15,2),count(*)::integer
    INTO v_total,v_total_items FROM public.order_items oi WHERE oi.order_id=v_order.id;

  UPDATE public.orders
     SET total_amount=v_total,
         total_items=v_total_items,
         quantity_review_required=false,
         customer_adjustment_note=CASE WHEN v_adjusted THEN
           coalesce(nullif(btrim(p_customer_note),''),'تنبيه: تم تعديل الأصناف/الكميات بحسب الكميات المتوفرة.')
           ELSE NULL END,
         admin_adjusted_at=CASE WHEN v_adjusted THEN pg_catalog.now() ELSE admin_adjusted_at END,
         updated_at=pg_catalog.now()
   WHERE id=v_order.id;

  -- Existing status trigger checks the customer, credit and available inventory. It then reserves stock,
  -- while the existing invoice trigger creates accounting documents in the same transaction.
  UPDATE public.orders SET status='confirmed',updated_at=pg_catalog.now() WHERE id=v_order.id;

  IF v_order.status IN ('returned','needs_customer_amendment','returned_for_adjustment') THEN
    UPDATE public.customer_order_amendments
       SET status='approved',
           reviewed_by_profile=v_actor,
           reviewed_at=pg_catalog.now(),
           review_note=nullif(left(btrim(coalesce(p_customer_note,'')),1000),''),
           updated_at=pg_catalog.now()
     WHERE order_id=v_order.id AND organization_id=v_org AND status='pending_review';
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='تعذر إغلاق مطالبة تعديل العميل؛ أُلغيت معاملة اعتماد الطلب بالكامل';
    END IF;
  END IF;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'order.review.approved','order',v_order.id,
    jsonb_build_object('previous_status',v_order.status,'previous_total',v_order.total_amount),
    jsonb_build_object('status','confirmed','total_amount',v_total,'changed_lines',v_changed_lines,'adjusted',v_adjusted,
      'payment_request_status','requested'));

  RETURN jsonb_build_object(
    'order_id',v_order.id,'status','confirmed','total_amount',v_total,'total_items',v_total_items,
    'quantity_review_required',false,'adjusted',v_adjusted,'changed_lines',v_changed_lines,
    'payment_request_status','requested'
  );
END;
$$;
REVOKE ALL ON FUNCTION public.review_order_lines(uuid,jsonb,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.review_order_lines(uuid,jsonb,text,text) TO authenticated;
COMMENT ON TABLE public.customer_order_amendments IS
  'Tenant-scoped customer quantity amendment proposals for returned pre-confirmation orders. Customer writes are accepted only through submit_customer_order_amendment; only staff review_order_lines can approve or reject.';
COMMENT ON FUNCTION public.submit_customer_order_amendment(uuid,jsonb,text,text) IS
  'Accepts an exact full-order quantity proposal from the authenticated primary customer profile. It never accepts prices or changes order totals, status, inventory, invoice or payment state.';

-- SOURCE: 20261106230200_storefront_unavailable_product_search_demand.sql
CREATE TABLE IF NOT EXISTS public.storefront_search_demand_coverage (
  organization_id uuid PRIMARY KEY REFERENCES public.organizations(id) ON DELETE CASCADE,
  tracking_started_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp()
);
GRANT ALL ON TABLE public."storefront_search_demand_coverage" TO service_role;
INSERT INTO public.storefront_search_demand_coverage (organization_id, tracking_started_at)
SELECT o.id, pg_catalog.clock_timestamp()
FROM public.organizations o
ON CONFLICT (organization_id) DO NOTHING;
CREATE OR REPLACE FUNCTION public.initialize_storefront_search_demand_coverage()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
BEGIN
  INSERT INTO public.storefront_search_demand_coverage (organization_id, tracking_started_at)
  VALUES (NEW.id, pg_catalog.clock_timestamp())
  ON CONFLICT (organization_id) DO NOTHING;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.initialize_storefront_search_demand_coverage() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS organizations_storefront_search_demand_coverage ON public.organizations;
CREATE TRIGGER organizations_storefront_search_demand_coverage
AFTER INSERT ON public.organizations
FOR EACH ROW
EXECUTE FUNCTION public.initialize_storefront_search_demand_coverage();
CREATE TABLE IF NOT EXISTS public.storefront_unavailable_product_search_observations (
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  searcher_fingerprint text NOT NULL
    CHECK (searcher_fingerprint ~ '^[0-9a-f]{32}$'),
  product_id uuid NOT NULL,
  observed_on date NOT NULL,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp(),
  CONSTRAINT storefront_unavailable_product_search_daily_unique
    UNIQUE (organization_id, searcher_fingerprint, product_id, observed_on)
);
GRANT ALL ON TABLE public."storefront_unavailable_product_search_observations" TO service_role;
CREATE INDEX IF NOT EXISTS storefront_unavailable_search_period_product_idx
  ON public.storefront_unavailable_product_search_observations
    (organization_id, observed_on, product_id);
ALTER TABLE public.storefront_unavailable_product_search_observations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.storefront_search_demand_coverage ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.storefront_unavailable_product_search_observations
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.storefront_search_demand_coverage
  FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.record_storefront_unavailable_product_search(
  p_search text,
  p_product_ids uuid[],
  p_category_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_context jsonb;
  v_warehouse_id uuid;
  v_search text;
  v_search_compact text;
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_day date;
  v_submitted integer;
  v_verified integer := 0;
  v_inserted integer := 0;
  v_searcher_fingerprint text;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR public.is_staff()
     OR NOT EXISTS (
       SELECT 1
       FROM public.profiles p
       JOIN public.user_roles r ON r.profile_id = p.id
       WHERE p.id = v_actor
         AND p.auth_user_id = auth.uid()
         AND p.organization_id = v_org
         AND p.is_active = true
         AND r.role = 'customer'
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active same-organization customer profile required for search observation';
  END IF;

  v_context := public.get_current_tenant_context();
  v_warehouse_id := NULLIF(v_context->>'warehouse_id','')::uuid;

  v_search := pg_catalog.btrim(public.normalize_storefront_catalog_search(coalesce(p_search,'')));
  v_search_compact := pg_catalog.regexp_replace(v_search, '[[:space:]]+', '', 'g');

  IF pg_catalog.char_length(v_search) < 2 OR pg_catalog.char_length(v_search) > 120
     OR p_product_ids IS NULL
     OR pg_catalog.cardinality(p_product_ids) < 1
     OR pg_catalog.cardinality(p_product_ids) > 24
     OR pg_catalog.array_position(p_product_ids, NULL) IS NOT NULL
     OR (SELECT pg_catalog.count(DISTINCT x)::integer
           FROM pg_catalog.unnest(p_product_ids) AS requested(x))
          <> pg_catalog.cardinality(p_product_ids) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='search observation input is outside its allowed bounds';
  END IF;

  IF p_category_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.categories c
    WHERE c.id = p_category_id
      AND c.organization_id = v_org
      AND c.is_active = true
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='search category is not active in the current organization';
  END IF;

  IF v_warehouse_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.warehouses w
    WHERE w.id = v_warehouse_id
      AND w.organization_id = v_org
      AND w.is_active = true
  ) THEN
    RETURN pg_catalog.jsonb_build_object(
      'status','UNAVAILABLE',
      'reason','ACTIVE_WAREHOUSE_UNAVAILABLE',
      'verifiedProductCount',0,
      'insertedObservationCount',0,
      'duplicateObservationCount',0,
      'sideEffects','NONE'
    );
  END IF;

  WITH requested AS MATERIALIZED (
    SELECT x AS product_id
    FROM pg_catalog.unnest(p_product_ids) AS submitted(x)
  ),
  matched AS MATERIALIZED (
    SELECT p.id, inv.quantity_available
    FROM public.products p
    LEFT JOIN LATERAL (
      SELECT ib.quantity_available
      FROM public.inventory_balances ib
      WHERE ib.product_id = p.id
        AND ib.warehouse_id = v_warehouse_id
        AND EXISTS (
          SELECT 1 FROM public.warehouses w
          WHERE w.id = ib.warehouse_id
            AND w.organization_id = v_org
            AND w.is_active = true
        )
      ORDER BY ib.id
      LIMIT 1
    ) inv ON true
    WHERE p.organization_id = v_org
      AND p.status = 'active'
      AND (p_category_id IS NULL OR p.category_id = p_category_id)
      AND (
        pg_catalog.regexp_replace(
          public.normalize_storefront_catalog_search(p.item_code),
          '[[:space:]]+','','g'
        ) LIKE v_search_compact || '%'
        OR pg_catalog.regexp_replace(
          public.normalize_storefront_catalog_search(coalesce(p.sku,'')),
          '[[:space:]]+','','g'
        ) LIKE v_search_compact || '%'
        OR pg_catalog.regexp_replace(
          public.normalize_storefront_catalog_search(coalesce(p.barcode,'')),
          '[[:space:]]+','','g'
        ) LIKE v_search_compact || '%'
        OR NOT EXISTS (
          SELECT 1
          FROM pg_catalog.regexp_split_to_table(v_search, '[[:space:]]+') AS q(token)
          WHERE q.token <> ''
            AND NOT (
              EXISTS (
                SELECT 1
                FROM pg_catalog.regexp_split_to_table(
                  public.normalize_storefront_catalog_search(p.name),
                  '[[:space:]]+'
                ) AS n(token)
                WHERE public.storefront_catalog_token_matches(n.token, q.token)
              )
              OR EXISTS (
                SELECT 1
                FROM pg_catalog.regexp_split_to_table(
                  public.normalize_storefront_catalog_search(coalesce(p.name_en,'')),
                  '[[:space:]]+'
                ) AS n(token)
                WHERE public.storefront_catalog_token_matches(n.token, q.token)
              )
              OR EXISTS (
                SELECT 1
                FROM pg_catalog.regexp_split_to_table(
                  public.normalize_storefront_catalog_search(coalesce(p.description,'')),
                  '[[:space:]]+'
                ) AS n(token)
                WHERE public.storefront_catalog_token_matches(n.token, q.token)
              )
            )
        )
      )
  ),
  eligible AS MATERIALIZED (
    SELECT r.product_id
    FROM requested r
    JOIN matched m ON m.id = r.product_id
    WHERE m.quantity_available = 0
  )
  SELECT pg_catalog.count(*)::integer
  INTO v_verified
  FROM eligible;

  v_submitted := pg_catalog.cardinality(p_product_ids);
  IF v_verified <> v_submitted THEN
    RETURN pg_catalog.jsonb_build_object(
      'status','STALE',
      'reason','SEARCH_RESULT_OR_AVAILABILITY_CHANGED',
      'verifiedProductCount',v_verified,
      'submittedProductCount',v_submitted,
      'insertedObservationCount',0,
      'duplicateObservationCount',0,
      'sideEffects','NONE'
    );
  END IF;

  v_day := (v_now AT TIME ZONE 'UTC')::date;
  v_searcher_fingerprint := pg_catalog.md5(v_org::text || ':' || v_actor::text);

  INSERT INTO public.storefront_unavailable_product_search_observations (
    organization_id, searcher_fingerprint, product_id, observed_on, created_at
  )
  SELECT v_org, v_searcher_fingerprint, requested.product_id, v_day, v_now
  FROM pg_catalog.unnest(p_product_ids) AS requested(product_id)
  ON CONFLICT (organization_id, searcher_fingerprint, product_id, observed_on) DO NOTHING;

  GET DIAGNOSTICS v_inserted = ROW_COUNT;

  RETURN pg_catalog.jsonb_build_object(
    'status','RECORDED',
    'observedOn',v_day,
    'verifiedProductCount',v_verified,
    'insertedObservationCount',v_inserted,
    'duplicateObservationCount',v_verified-v_inserted,
    'sideEffects','ANALYTICS_ONLY'
  );
END
$function$;
REVOKE ALL ON FUNCTION public.record_storefront_unavailable_product_search(text, uuid[], uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_storefront_unavailable_product_search(text, uuid[], uuid)
  TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_unavailable_product_search_demand(
  p_from date,
  p_to date,
  p_as_of timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_as_of_date date;
  v_tracking_started_at timestamptz;
  v_tracking_started_on date;
  v_tracking_complete boolean := false;
  v_total_count bigint := 0;
  v_rows jsonb := '[]'::jsonb;
  v_returned_count integer := 0;
  v_complete_population boolean := false;
  v_status text;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.is_staff()
     OR NOT public.operational_tasks_can_manage()
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
       WHERE p.id = v_actor
         AND p.auth_user_id = auth.uid()
         AND p.organization_id = v_org
         AND p.is_active = true
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active same-organization manager permission required for product search demand';
  END IF;

  IF p_from IS NULL OR p_to IS NULL OR p_from > p_to
     OR p_to - p_from > 364
     OR p_as_of IS NULL
     OR p_as_of > v_now + interval '5 minutes'
     OR p_as_of < v_now - interval '5 minutes'
     OR p_to <> (p_as_of AT TIME ZONE 'UTC')::date THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='product search demand period or as-of is invalid';
  END IF;

  SELECT c.tracking_started_at
  INTO v_tracking_started_at
  FROM public.storefront_search_demand_coverage c
  WHERE c.organization_id = v_org;

  IF v_tracking_started_at IS NULL THEN
    RETURN pg_catalog.jsonb_build_object(
      'status','PARTIAL',
      'asOf',p_as_of,
      'period',pg_catalog.jsonb_build_object('from',p_from,'to',p_to),
      'coverageStartedOn',NULL,
      'totalCount',0,
      'returnedCount',0,
      'completePopulation',false,
      'products','[]'::jsonb,
      'sourceTables',pg_catalog.jsonb_build_array('storefront_unavailable_product_search_observations','products'),
      'sideEffects','NONE',
      'warnings',pg_catalog.jsonb_build_array('SEARCH_DEMAND_COVERAGE_START_MISSING')
    );
  END IF;

  v_tracking_started_on := (v_tracking_started_at AT TIME ZONE 'UTC')::date;
  v_tracking_complete := p_from >= v_tracking_started_on
    AND v_tracking_started_at <= p_as_of;

  WITH product_aggregate AS MATERIALIZED (
    SELECT
      e.product_id,
      pg_catalog.count(*)::bigint AS search_count,
      pg_catalog.count(DISTINCT e.searcher_fingerprint)::bigint AS distinct_searchers,
      pg_catalog.min(e.observed_on) AS first_observed_on,
      pg_catalog.max(e.observed_on) AS last_observed_on,
      pg_catalog.max(e.created_at) AS source_timestamp
    FROM public.storefront_unavailable_product_search_observations e
    WHERE e.organization_id = v_org
      AND e.observed_on >= p_from
      AND e.observed_on <= p_to
      AND e.created_at <= p_as_of
    GROUP BY e.product_id
  ),
  counted AS (
    SELECT pg_catalog.count(*)::bigint AS total_count
    FROM product_aggregate
  ),
  selected AS (
    SELECT
      a.*,
      p.name AS product_label
    FROM product_aggregate a
    LEFT JOIN public.products p
      ON p.id = a.product_id
     AND p.organization_id = v_org
    ORDER BY a.search_count DESC, a.distinct_searchers DESC, a.product_id
    LIMIT 500
  )
  SELECT
    c.total_count,
    pg_catalog.count(s.product_id)::integer,
    coalesce(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'productRef',s.product_id,
          'productLabel',s.product_label,
          'searchCount',s.search_count,
          'distinctSearchers',s.distinct_searchers,
          'firstObservedOn',s.first_observed_on,
          'lastObservedOn',s.last_observed_on,
          'sourceTimestamp',s.source_timestamp
        )
        ORDER BY s.search_count DESC, s.distinct_searchers DESC, s.product_id
      ) FILTER (WHERE s.product_id IS NOT NULL),
      '[]'::jsonb
    )
  INTO v_total_count,v_returned_count,v_rows
  FROM counted c
  LEFT JOIN selected s ON true
  GROUP BY c.total_count;

  v_complete_population := v_tracking_complete AND v_total_count <= 500;
  v_status := CASE
    WHEN NOT v_complete_population THEN 'PARTIAL'
    WHEN v_total_count = 0 THEN 'EMPTY'
    ELSE 'VERIFIED'
  END;

  RETURN pg_catalog.jsonb_build_object(
    'status',v_status,
    'asOf',p_as_of,
    'period',pg_catalog.jsonb_build_object('from',p_from,'to',p_to),
    'coverageStartedOn',v_tracking_started_on,
    'totalCount',v_total_count,
    'returnedCount',v_returned_count,
    'completePopulation',v_complete_population,
    'products',v_rows,
    'sourceTables',pg_catalog.jsonb_build_array(
      'storefront_unavailable_product_search_observations','products'
    ),
    'sideEffects','NONE',
    'warnings',CASE
      WHEN NOT v_tracking_complete
        THEN pg_catalog.jsonb_build_array('SEARCH_DEMAND_WINDOW_PRECEDES_TRACKING_COVERAGE')
      WHEN v_total_count > 500
        THEN pg_catalog.jsonb_build_array('SEARCH_DEMAND_PRODUCT_LIMIT_REACHED')
      ELSE '[]'::jsonb
    END
  );
END
$function$;
REVOKE ALL ON FUNCTION public.fetch_unavailable_product_search_demand(date, date, timestamptz)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fetch_unavailable_product_search_demand(date, date, timestamptz)
  TO authenticated;
COMMENT ON FUNCTION public.record_storefront_unavailable_product_search(text, uuid[], uuid) IS
  'Records only currently server-verified zero-available product references from an authenticated same-tenant customer search. Never persists raw search text or customer identity; one pseudonymous customer/product observation per UTC day.';
COMMENT ON FUNCTION public.fetch_unavailable_product_search_demand(date, date, timestamptz) IS
  'Manager-only aggregate of customer searches that surfaced active catalog products with known zero available quantity. Historical periods before tracking coverage and populations over 500 products remain PARTIAL. No customer identity, raw query, price or order data is returned.';

-- SOURCE: 20261106231000_customer_return_source_task_reopen_guard.sql
CREATE OR REPLACE FUNCTION public.upsert_operational_task(
  p_org uuid,p_title text,p_description text,p_role text,p_priority text,p_type text,
  p_event_key text,p_entity_type text,p_entity_id uuid,p_due_at timestamptz DEFAULT NULL,
  p_payload jsonb DEFAULT '{}'::jsonb,p_reopen boolean DEFAULT false
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_id uuid;
  v_title text:=pg_catalog.btrim(coalesce(p_title,''));
  v_payload jsonb:=coalesce(p_payload,'{}'::jsonb);
BEGIN
  IF p_org IS NULL OR v_title='' OR length(v_title)>240 OR p_event_key IS NULL OR length(p_event_key)>240 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid organization, title and source event key are required';
  END IF;
  IF p_role NOT IN ('sales','accountant','warehouse','purchasing','management','operations')
     OR p_priority NOT IN ('low','medium','high','critical') OR jsonb_typeof(v_payload) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid operational task attributes';
  END IF;

  INSERT INTO public.ai_tasks(organization_id,title,description,task_type,priority,status,task_role,
    source_event_key,source_entity_type,source_entity_id,due_at,task_payload,updated_at)
  VALUES(p_org,v_title,nullif(pg_catalog.left(coalesce(p_description,''),2000),''),p_type,p_priority,'pending',p_role,
    p_event_key,p_entity_type,p_entity_id,p_due_at,v_payload,now())
  ON CONFLICT (organization_id,source_event_key) WHERE source_event_key IS NOT NULL
  DO UPDATE SET
    title=EXCLUDED.title,
    description=EXCLUDED.description,
    task_type=EXCLUDED.task_type,
    task_role=EXCLUDED.task_role,
    source_entity_type=EXCLUDED.source_entity_type,
    source_entity_id=EXCLUDED.source_entity_id,
    task_payload=EXCLUDED.task_payload
      || CASE WHEN public.ai_tasks.task_payload ? 'manager_cancellation'
        THEN jsonb_build_object('manager_cancellation',public.ai_tasks.task_payload->'manager_cancellation')
        ELSE '{}'::jsonb END
      || CASE WHEN public.ai_tasks.task_payload ? 'source_cancellation'
        THEN jsonb_build_object('source_cancellation',public.ai_tasks.task_payload->'source_cancellation')
        ELSE '{}'::jsonb END
      || CASE WHEN public.ai_tasks.task_payload ? 'manager_overrides'
        THEN jsonb_build_object('manager_overrides',public.ai_tasks.task_payload->'manager_overrides')
        ELSE '{}'::jsonb END,
    priority=CASE
      WHEN public.ai_tasks.task_payload ? 'manager_overrides'
      THEN coalesce(public.ai_tasks.task_payload->'manager_overrides'->>'priority',EXCLUDED.priority)
      ELSE EXCLUDED.priority
    END,
    due_at=CASE
      WHEN public.ai_tasks.task_payload ? 'manager_overrides'
      THEN NULLIF(public.ai_tasks.task_payload->'manager_overrides'->>'due_at','')::timestamptz
      ELSE EXCLUDED.due_at
    END,
    status=CASE
      WHEN public.ai_tasks.status='cancelled'
       AND (public.ai_tasks.task_payload ? 'manager_cancellation'
         OR public.ai_tasks.task_payload ? 'source_cancellation') THEN 'cancelled'
      WHEN p_reopen AND public.ai_tasks.status IN ('completed','cancelled') THEN 'pending'
      ELSE public.ai_tasks.status
    END,
    completed_at=CASE
      WHEN public.ai_tasks.status='cancelled'
       AND (public.ai_tasks.task_payload ? 'manager_cancellation'
         OR public.ai_tasks.task_payload ? 'source_cancellation') THEN NULL
      WHEN p_reopen AND public.ai_tasks.status IN ('completed','cancelled') THEN NULL
      ELSE public.ai_tasks.completed_at
    END,
    completed_by=CASE
      WHEN public.ai_tasks.status='cancelled'
       AND (public.ai_tasks.task_payload ? 'manager_cancellation'
         OR public.ai_tasks.task_payload ? 'source_cancellation') THEN NULL
      WHEN p_reopen AND public.ai_tasks.status IN ('completed','cancelled') THEN NULL
      ELSE public.ai_tasks.completed_by
    END,
    resolution_note=CASE
      WHEN public.ai_tasks.status='cancelled'
       AND (public.ai_tasks.task_payload ? 'manager_cancellation'
         OR public.ai_tasks.task_payload ? 'source_cancellation') THEN public.ai_tasks.resolution_note
      WHEN p_reopen AND public.ai_tasks.status IN ('completed','cancelled') THEN NULL
      ELSE public.ai_tasks.resolution_note
    END,
    updated_at=now()
  RETURNING id INTO v_id;

  RETURN v_id;
END;
$function$;
REVOKE ALL ON FUNCTION public.upsert_operational_task(uuid,text,text,text,text,text,text,text,uuid,timestamptz,jsonb,boolean)
  FROM PUBLIC,anon,authenticated;
COMMENT ON FUNCTION public.upsert_operational_task(uuid,text,text,text,text,text,text,text,uuid,timestamptz,jsonb,boolean) IS
  'Internal idempotent source-task upsert; preserves manager cancellations, source cancellations and manager overrides across source reconciliation.';
CREATE OR REPLACE FUNCTION public.update_operational_task_status(
  p_task_id uuid,
  p_status text,
  p_resolution_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_task public.ai_tasks%ROWTYPE;
  v_old_status text;
  v_is_manager boolean:=public.operational_tasks_can_manage();
  v_roles text[];
  v_note text:=nullif(pg_catalog.left(pg_catalog.btrim(coalesce(p_resolution_note,'')),1000),'');
  v_payload jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='authenticated operational profile required';
  END IF;
  IF p_status IS NULL OR p_status NOT IN ('pending','in_progress','completed','cancelled') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='unsupported task status';
  END IF;
  SELECT coalesce(array_agg(r.role),'{}'::text[]) INTO v_roles
    FROM public.profiles p
    LEFT JOIN public.user_roles r ON r.profile_id=p.id
   WHERE p.id=v_actor
     AND p.auth_user_id=auth.uid()
     AND p.is_active
     AND p.organization_id=v_org;
  IF cardinality(coalesce(v_roles,'{}'::text[]))=0 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active profile and organization required';
  END IF;

  SELECT t.* INTO v_task
    FROM public.ai_tasks t
   WHERE t.id=p_task_id
     AND t.organization_id=v_org
   FOR UPDATE;

  IF NOT FOUND OR NOT public.can_view_operational_task_role(v_task.task_role) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='task is unavailable for this role or organization';
  END IF;
  IF v_task.assigned_to IS NOT NULL AND v_task.assigned_to<>v_actor AND NOT v_is_manager THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='task is assigned to another user';
  END IF;
  IF v_task.status='cancelled'
     AND v_task.task_payload ? 'source_cancellation'
     AND p_status<>'cancelled' THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='the source return request was cancelled; create a new request instead of reopening this task';
  END IF;
  IF v_task.status IN ('completed','cancelled') AND p_status NOT IN (v_task.status,'pending') AND NOT v_is_manager THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='only a manager may reopen a closed task';
  END IF;
  IF v_task.status='completed' AND p_status<>'completed' AND NOT v_is_manager THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='only a manager may reopen a completed task';
  END IF;
  IF v_task.status='cancelled' AND p_status<>'cancelled' AND NOT v_is_manager THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='only a manager may reopen a cancelled task';
  END IF;
  IF p_status='cancelled' AND NOT v_is_manager THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='only a manager may cancel a task';
  END IF;

  v_old_status:=v_task.status;
  v_payload:=coalesce(v_task.task_payload,'{}'::jsonb);
  IF v_old_status='cancelled' AND p_status='pending' AND v_payload ? 'manager_cancellation' THEN
    v_payload:=v_payload - 'manager_cancellation';
  END IF;

  UPDATE public.ai_tasks
     SET status=p_status,
         assigned_to=CASE WHEN p_status='in_progress' THEN coalesce(assigned_to,v_actor) ELSE assigned_to END,
         completed_at=CASE WHEN p_status='completed' THEN coalesce(completed_at,now()) ELSE NULL END,
         completed_by=CASE WHEN p_status='completed' THEN v_actor ELSE NULL END,
         resolution_note=CASE WHEN p_status='completed' THEN coalesce(v_note,resolution_note) ELSE NULL END,
         task_payload=v_payload,
         updated_at=now()
   WHERE id=v_task.id
     AND organization_id=v_org;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'operational_task.status_changed','ai_task',v_task.id,
    jsonb_build_object(
      'status',v_old_status,
      'manager_cancellation',v_task.task_payload->'manager_cancellation',
      'source_cancellation',v_task.task_payload->'source_cancellation'
    ),
    jsonb_build_object(
      'status',p_status,
      'assigned_to',CASE WHEN p_status='in_progress' THEN coalesce(v_task.assigned_to,v_actor) ELSE v_task.assigned_to END,
      'resolution_note',v_note,
      'manager_cancellation_cleared',v_old_status='cancelled' AND p_status='pending' AND (v_task.task_payload ? 'manager_cancellation'),
      'source_cancellation',v_payload->'source_cancellation'
    ));

  RETURN pg_catalog.jsonb_build_object(
    'id',v_task.id,
    'status',p_status,
    'assigned_to',CASE WHEN p_status='in_progress' THEN coalesce(v_task.assigned_to,v_actor) ELSE v_task.assigned_to END,
    'cancellation_marker_cleared',v_old_status='cancelled' AND p_status='pending' AND (v_task.task_payload ? 'manager_cancellation'),
    'source_cancellation_locked',v_task.task_payload ? 'source_cancellation'
  );
END;
$function$;

-- SOURCE: 20261106232000_customer_return_history_paged_reader.sql
CREATE OR REPLACE FUNCTION public.list_my_customer_return_history(
  p_after_created_at timestamptz DEFAULT NULL,
  p_after_id uuid DEFAULT NULL,
  p_limit integer DEFAULT 50,
  p_search text DEFAULT NULL,
  p_status text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_customer public.customers%ROWTYPE;
  v_search text:=pg_catalog.lower(pg_catalog.btrim(coalesce(p_search,'')));
  v_status text:=nullif(pg_catalog.lower(pg_catalog.btrim(coalesce(p_status,''))),'');
  v_total_count integer:=0;
  v_requests jsonb:='[]'::jsonb;
  v_has_more boolean:=false;
  v_next_created_at timestamptz;
  v_next_id uuid;
  v_as_of timestamptz:=pg_catalog.now();
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor
     AND p.auth_user_id=auth.uid()
     AND p.is_active;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active customer profile required to read return history';
  END IF;

  SELECT c.* INTO v_customer
    FROM public.customers c
   WHERE c.profile_id=v_actor
     AND c.organization_id=v_org
     AND c.status='approved'
   ORDER BY c.created_at,c.id
   LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='approved customer account required to read return history';
  END IF;

  IF p_limit IS NULL OR p_limit<1 OR p_limit>50 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='return history page size must be between 1 and 50';
  END IF;
  IF (p_after_created_at IS NULL) IS DISTINCT FROM (p_after_id IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='both return history cursor values must be supplied together';
  END IF;
  IF p_after_created_at IS NOT NULL AND p_after_created_at>v_as_of THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='return history cursor cannot be in the future';
  END IF;
  IF pg_catalog.char_length(v_search)>120 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='return history search must contain 120 characters or fewer';
  END IF;
  IF v_status IS NOT NULL AND v_status NOT IN (
    'submitted','under_review','approved','rejected','received','closed','cancelled'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='return history status filter is invalid';
  END IF;

  -- Treat LIKE metacharacters as ordinary input, not as caller-controlled wildcards.
  v_search:=pg_catalog.replace(v_search,pg_catalog.chr(92),'');
  v_search:=pg_catalog.regexp_replace(v_search,'[%_]','','g');
  v_search:=nullif(v_search,'');

  SELECT pg_catalog.count(*)::integer INTO v_total_count
    FROM public.customer_return_requests r
    JOIN public.orders o
      ON o.id=r.order_id
     AND o.organization_id=r.organization_id
   WHERE r.organization_id=v_org
     AND r.customer_id=v_customer.id
     AND (v_status IS NULL OR r.status=v_status)
     AND (
       v_search IS NULL
       OR o.order_number ILIKE '%' || v_search || '%'
       OR r.request_number ILIKE '%' || v_search || '%'
       OR r.status ILIKE '%' || v_search || '%'
       OR r.reason ILIKE '%' || v_search || '%'
       OR coalesce(r.notes,'') ILIKE '%' || v_search || '%'
       OR coalesce(r.review_note,'') ILIKE '%' || v_search || '%'
       OR coalesce(r.customer_cancellation_reason,'') ILIKE '%' || v_search || '%'
       OR EXISTS (
         SELECT 1
           FROM public.customer_return_request_items sri
          WHERE sri.organization_id=v_org
            AND sri.return_request_id=r.id
            AND (
              sri.product_name_snapshot ILIKE '%' || v_search || '%'
              OR coalesce(sri.item_code_snapshot,'') ILIKE '%' || v_search || '%'
            )
       )
     );

  WITH scoped AS MATERIALIZED (
    SELECT r.id,r.request_number,r.status,r.reason,r.notes,r.review_note,
           r.customer_cancelled_at,r.customer_cancellation_reason,r.created_at,
           o.id AS order_id,o.order_number,o.status AS order_status,o.created_at AS order_created_at
      FROM public.customer_return_requests r
      JOIN public.orders o
        ON o.id=r.order_id
       AND o.organization_id=r.organization_id
     WHERE r.organization_id=v_org
       AND r.customer_id=v_customer.id
       AND (v_status IS NULL OR r.status=v_status)
       AND (
         v_search IS NULL
         OR o.order_number ILIKE '%' || v_search || '%'
         OR r.request_number ILIKE '%' || v_search || '%'
         OR r.status ILIKE '%' || v_search || '%'
         OR r.reason ILIKE '%' || v_search || '%'
         OR coalesce(r.notes,'') ILIKE '%' || v_search || '%'
         OR coalesce(r.review_note,'') ILIKE '%' || v_search || '%'
         OR coalesce(r.customer_cancellation_reason,'') ILIKE '%' || v_search || '%'
         OR EXISTS (
           SELECT 1
             FROM public.customer_return_request_items sri
            WHERE sri.organization_id=v_org
              AND sri.return_request_id=r.id
              AND (
                sri.product_name_snapshot ILIKE '%' || v_search || '%'
                OR coalesce(sri.item_code_snapshot,'') ILIKE '%' || v_search || '%'
              )
         )
       )
  ),
  page_plus_one AS MATERIALIZED (
    SELECT *
      FROM scoped
     WHERE p_after_created_at IS NULL
        OR (created_at,id)<(p_after_created_at,p_after_id)
     ORDER BY created_at DESC,id DESC
     LIMIT p_limit+1
  ),
  page AS MATERIALIZED (
    SELECT *
      FROM page_plus_one
     ORDER BY created_at DESC,id DESC
     LIMIT p_limit
  ),
  line_rollup AS (
    SELECT ri.return_request_id,
           pg_catalog.jsonb_agg(
             pg_catalog.jsonb_build_object(
               'order_item_id',ri.order_item_id,
               'item_code',ri.item_code_snapshot,
               'product_name',ri.product_name_snapshot,
               'unit',ri.unit_snapshot,
               'requested_quantity',ri.requested_quantity
             ) ORDER BY ri.created_at,ri.id
           ) AS items
      FROM public.customer_return_request_items ri
      JOIN page p ON p.id=ri.return_request_id
     WHERE ri.organization_id=v_org
     GROUP BY ri.return_request_id
  )
  SELECT
    coalesce(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'order_id',p.order_id,
          'order_number',p.order_number,
          'order_status',p.order_status,
          'order_created_at',p.order_created_at,
          'request',pg_catalog.jsonb_build_object(
            'id',p.id,
            'request_number',p.request_number,
            'status',p.status,
            'reason',p.reason,
            'notes',p.notes,
            'review_note',p.review_note,
            'customer_cancelled_at',p.customer_cancelled_at,
            'customer_cancellation_reason',p.customer_cancellation_reason,
            'created_at',p.created_at,
            'items',coalesce(l.items,'[]'::jsonb)
          )
        ) ORDER BY p.created_at DESC,p.id DESC
      ),'[]'::jsonb
    ),
    coalesce((SELECT pg_catalog.count(*)>p_limit FROM page_plus_one),false),
    (SELECT last_page.created_at FROM page last_page ORDER BY last_page.created_at ASC,last_page.id ASC LIMIT 1),
    (SELECT last_page.id FROM page last_page ORDER BY last_page.created_at ASC,last_page.id ASC LIMIT 1)
    INTO v_requests,v_has_more,v_next_created_at,v_next_id
    FROM page p
    LEFT JOIN line_rollup l ON l.return_request_id=p.id;

  RETURN pg_catalog.jsonb_build_object(
    'as_of',v_as_of,
    'total_count',v_total_count,
    'page_size',p_limit,
    'has_more',v_has_more,
    'next_cursor',CASE WHEN v_has_more AND v_next_created_at IS NOT NULL
      THEN pg_catalog.jsonb_build_object('created_at',v_next_created_at,'id',v_next_id)
      ELSE NULL END,
    'requests',v_requests,
    'side_effects','NONE'
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.list_my_customer_return_history(timestamptz,uuid,integer,text,text)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.list_my_customer_return_history(timestamptz,uuid,integer,text,text)
  TO authenticated;
COMMENT ON FUNCTION public.list_my_customer_return_history(timestamptz,uuid,integer,text,text) IS
  'Authenticated active approved customer reads their same-tenant return requests directly, with stable descending created_at/id keyset pages, validated source-status filter and server-side search across request/order/item evidence. Returns no unrelated customer data and performs no writes.';

-- SOURCE: 20261106233000_customer_service_portal_paged_reader.sql
CREATE OR REPLACE FUNCTION public.get_my_customer_service_cases_page(
  p_after_created_at timestamptz DEFAULT NULL,
  p_after_id uuid DEFAULT NULL,
  p_limit integer DEFAULT 50,
  p_search text DEFAULT NULL,
  p_status text DEFAULT NULL,
  p_case_type text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_customer uuid:=public.current_customer_id();
  v_search text:=pg_catalog.lower(pg_catalog.btrim(coalesce(p_search,'')));
  v_status text:=nullif(pg_catalog.lower(pg_catalog.btrim(coalesce(p_status,''))),'');
  v_type text:=nullif(pg_catalog.lower(pg_catalog.btrim(coalesce(p_case_type,''))),'');
  v_total_count integer:=0;
  v_cases jsonb:='[]'::jsonb;
  v_has_more boolean:=false;
  v_next_created_at timestamptz;
  v_next_id uuid;
  v_as_of timestamptz:=pg_catalog.now();
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR v_customer IS NULL
     OR public.is_staff()
     OR NOT public.current_customer_can('service.cases.read')
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor
          AND p.auth_user_id=auth.uid()
          AND p.organization_id=v_org
          AND p.is_active
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles r
        WHERE r.profile_id=v_actor AND r.role='customer'
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active customer membership with case-read permission is required';
  END IF;

  PERFORM 1 FROM public.customers c
   WHERE c.id=v_customer
     AND c.organization_id=v_org
     AND c.status='approved'
   FOR KEY SHARE;
  IF NOT FOUND OR public.current_customer_id() IS DISTINCT FROM v_customer THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='customer company membership is no longer active';
  END IF;

  IF p_limit IS NULL OR p_limit<1 OR p_limit>50 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='customer service case page size must be between 1 and 50';
  END IF;
  IF (p_after_created_at IS NULL) IS DISTINCT FROM (p_after_id IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='both customer service case cursor values must be supplied together';
  END IF;
  IF p_after_created_at IS NOT NULL AND p_after_created_at>v_as_of THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='customer service case cursor cannot be in the future';
  END IF;
  IF pg_catalog.char_length(v_search)>120 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='customer service search must contain 120 characters or fewer';
  END IF;
  IF v_status IS NOT NULL AND v_status NOT IN ('open','in_progress','waiting_customer','resolved','closed') THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='customer service case status filter is invalid';
  END IF;
  IF v_type IS NOT NULL AND v_type NOT IN ('complaint','inquiry','service_request','delivery_issue','other') THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='customer service case type filter is invalid';
  END IF;

  v_search:=pg_catalog.replace(v_search,pg_catalog.chr(92),'');
  v_search:=pg_catalog.regexp_replace(v_search,'[%_]','','g');
  v_search:=nullif(v_search,'');

  SELECT pg_catalog.count(*)::integer INTO v_total_count
    FROM public.customer_service_cases cs
   WHERE cs.organization_id=v_org
     AND cs.customer_id=v_customer
     AND (v_status IS NULL OR cs.status=v_status)
     AND (v_type IS NULL OR cs.case_type=v_type)
     AND (
       v_search IS NULL
       OR cs.case_code ILIKE '%' || v_search || '%'
       OR cs.subject ILIKE '%' || v_search || '%'
       OR cs.description ILIKE '%' || v_search || '%'
       OR cs.status ILIKE '%' || v_search || '%'
       OR cs.case_type ILIKE '%' || v_search || '%'
       OR cs.priority ILIKE '%' || v_search || '%'
       OR EXISTS (
         SELECT 1 FROM public.customer_service_case_messages sm
          WHERE sm.organization_id=v_org
            AND sm.customer_id=v_customer
            AND sm.case_id=cs.id
            AND sm.message ILIKE '%' || v_search || '%'
       )
     );

  WITH page_plus_one AS MATERIALIZED (
    SELECT cs.*
      FROM public.customer_service_cases cs
     WHERE cs.organization_id=v_org
       AND cs.customer_id=v_customer
       AND (v_status IS NULL OR cs.status=v_status)
       AND (v_type IS NULL OR cs.case_type=v_type)
       AND (
         v_search IS NULL
         OR cs.case_code ILIKE '%' || v_search || '%'
         OR cs.subject ILIKE '%' || v_search || '%'
         OR cs.description ILIKE '%' || v_search || '%'
         OR cs.status ILIKE '%' || v_search || '%'
         OR cs.case_type ILIKE '%' || v_search || '%'
         OR cs.priority ILIKE '%' || v_search || '%'
         OR EXISTS (
           SELECT 1 FROM public.customer_service_case_messages sm
            WHERE sm.organization_id=v_org
              AND sm.customer_id=v_customer
              AND sm.case_id=cs.id
              AND sm.message ILIKE '%' || v_search || '%'
         )
       )
       AND (
         p_after_created_at IS NULL
         OR (cs.created_at,cs.id)<(p_after_created_at,p_after_id)
       )
     ORDER BY cs.created_at DESC,cs.id DESC
     LIMIT p_limit+1
  ),
  page AS MATERIALIZED (
    SELECT * FROM page_plus_one
     ORDER BY created_at DESC,id DESC
     LIMIT p_limit
  )
  SELECT
    coalesce(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'id',p.id,
          'case_code',p.case_code,
          'case_type',p.case_type,
          'subject',p.subject,
          'description',p.description,
          'priority',p.priority,
          'status',p.status,
          'created_at',p.created_at,
          'updated_at',p.updated_at,
          'response_due_at',p.response_due_at,
          'resolution_due_at',p.resolution_due_at,
          'first_response_at',p.first_response_at,
          'resolved_at',p.resolved_at,
          'closed_at',p.closed_at,
          'can_reply',public.current_customer_can('service.cases.reply')
            AND p.status NOT IN ('resolved','closed'),
          'messages',(
            SELECT coalesce(
              pg_catalog.jsonb_agg(
                pg_catalog.jsonb_build_object(
                  'id',message_row.id,
                  'message',message_row.message,
                  'author_side',message_row.author_side,
                  'author_name',coalesce(
                    nullif(pg_catalog.btrim(author.full_name),''),
                    CASE WHEN message_row.author_side='staff' THEN 'فريق الأغبري' ELSE 'عضو الشركة' END
                  ),
                  'created_at',message_row.created_at
                ) ORDER BY message_row.created_at,message_row.id
              ),'[]'::jsonb
            )
            FROM (
              SELECT m.id,m.message,m.author_side,m.author_profile_id,m.created_at
                FROM public.customer_service_case_messages m
               WHERE m.organization_id=v_org
                 AND m.case_id=p.id
                 AND m.customer_id=v_customer
               ORDER BY m.created_at DESC,m.id DESC
               LIMIT 50
            ) message_row
            LEFT JOIN public.profiles author ON author.id=message_row.author_profile_id
          )
        ) ORDER BY p.created_at DESC,p.id DESC
      ),'[]'::jsonb
    ),
    coalesce((SELECT pg_catalog.count(*)>p_limit FROM page_plus_one),false),
    (SELECT last_page.created_at FROM page last_page ORDER BY last_page.created_at ASC,last_page.id ASC LIMIT 1),
    (SELECT last_page.id FROM page last_page ORDER BY last_page.created_at ASC,last_page.id ASC LIMIT 1)
    INTO v_cases,v_has_more,v_next_created_at,v_next_id
    FROM page p;

  RETURN pg_catalog.jsonb_build_object(
    'as_of',v_as_of,
    'total_count',v_total_count,
    'page_size',p_limit,
    'has_more',v_has_more,
    'next_cursor',CASE WHEN v_has_more AND v_next_created_at IS NOT NULL
      THEN pg_catalog.jsonb_build_object('created_at',v_next_created_at,'id',v_next_id)
      ELSE NULL END,
    'cases',v_cases,
    'side_effects','NONE'
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_my_customer_service_cases_page(timestamptz,uuid,integer,text,text,text)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_my_customer_service_cases_page(timestamptz,uuid,integer,text,text,text)
  TO authenticated;
COMMENT ON FUNCTION public.get_my_customer_service_cases_page(timestamptz,uuid,integer,text,text,text) IS
  'Customer-only same-tenant paged service case read. Uses stable created_at/id keyset, validated status/type filters and search over case fields/public messages. Includes only last 50 public messages per case; no internal notes, assignee, escalation or finance data. Read-only.';
NOTIFY pgrst, 'reload schema';
-- Deployment safety: isolate anonymous gallery visibility from staff-only helpers.
DROP POLICY IF EXISTS product_media_tenant_read ON public.product_media;
CREATE POLICY product_media_public_read ON public.product_media FOR SELECT TO anon
USING (EXISTS (SELECT 1 FROM public.products p WHERE p.id=product_media.product_id AND p.organization_id=public.public_storefront_organization_id() AND p.status='active'));
CREATE POLICY product_media_authenticated_read ON public.product_media FOR SELECT TO authenticated
USING (EXISTS (SELECT 1 FROM public.products p WHERE p.id=product_media.product_id AND ((p.organization_id=public.public_storefront_organization_id() AND p.status='active') OR (p.organization_id=public.current_organization_id() AND public.is_staff()))));
