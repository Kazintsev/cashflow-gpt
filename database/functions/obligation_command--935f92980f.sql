CREATE OR REPLACE FUNCTION public.obligation_command(p_key text, p_command text, p_args jsonb)
 RETURNS bigint
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
declare
 a alias for p_args; c alias for p_command;
 l public.obligation_log; e public.cash_flow_events; r public.cash_flow_rules; t public.transactions;
 old_state jsonb; new_state jsonb; res bigint; allowed text; eff date; amt numeric; paid numeric; funded numeric; committed numeric; isrule boolean;
begin
 perform pg_advisory_xact_lock(20260905,731);
 if nullif(btrim(p_key),'') is null or jsonb_typeof(a) is distinct from 'object' or a='{}' or a<>jsonb_strip_nulls(a) then raise exception 'key and non-null arguments required'; end if;
 select * into l from public.obligation_log where request_key=p_key;
 if found then
 if l.command is distinct from c or l.args<>a then raise exception 'request key conflict';end if;
 return l.result_id;end if;
 allowed:=case c
 when 'create_obligation' then 'description amount event_date period_start period_end account_id living_budget_exempt notes source_ref'
 when 'update_obligation' then 'event_id description amount event_date period_start period_end account_id notes expected_amount'
 when 'cancel_obligation' then 'event_id reason'
 when 'reconcile_invoice' then 'event_id amount description event_date notes account_id expected_paid expected_amount reason invoice_ref'
 when 'link_payment' then 'event_id transaction_id amount'
 when 'create_recurring_rule' then 'name amount payment_day schedule_type effective_from end_date account_id living_budget_exempt notes'
 when 'update_recurring_rule' then 'rule_id name amount payment_day schedule_type effective_from end_date account_id living_budget_exempt notes stop reason'
 end;
 if allowed is null or a-string_to_array(allowed,' ')<>'{}' then raise exception 'unknown command or arguments';end if;
 if exists(select from jsonb_each(a) j where case
 when j.key in ('amount','expected_paid','expected_amount','payment_day','account_id','rule_id','event_id','transaction_id') then jsonb_typeof(j.value)<>'number'
 when j.key in ('stop','living_budget_exempt') then jsonb_typeof(j.value)<>'boolean'
 else jsonb_typeof(j.value)<>'string' or btrim(a->>j.key)='' end)
 or exists(select from jsonb_object_keys(a) k where k in ('event_date','period_start','period_end','effective_from','end_date') and a->>k !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$') then raise exception 'invalid field type, empty text or date format';end if;
 amt:=(a->>'amount')::numeric;
 if amt<=0 or amt<>round(amt,2) then raise exception 'invalid RUB amount';end if;
 if a?'account_id' and not exists(select from public.accounts where id=(a->>'account_id')::bigint and account_type in ('bank','cash','payment_buffer')) then raise exception 'invalid account';end if;
 isrule:=c in ('create_recurring_rule','update_recurring_rule');
 if isrule then
 eff:=(a->>'effective_from')::date;
 if eff is null then raise exception 'effective_from required';end if;
 if c='update_recurring_rule' then
 select * into strict r from public.cash_flow_rules where id=(a->>'rule_id')::bigint for update;
 if not r.is_active or r.rule_type<>'recurring_obligation' or r.event_type is distinct from 'expense' or r.liability_id is not null or r.weekend_rule is not null or coalesce(r.calculation_method,'') not in ('fixed_amount','fixed_weekly_obligation') or eff<=r.start_date or eff>r.end_date or not a?'reason' then raise exception 'unsupported rule, effective date or missing reason';end if;
 if (r.schedule_type='monthly' or a->>'schedule_type'='monthly') and extract(day from eff)<>1 or r.schedule_type='weekly' and coalesce(a->>'schedule_type','weekly')='weekly' and extract(isodow from eff)<>1 then raise exception 'start at month or week boundary';end if;
 if exists(select from public.cash_flow_events x where x.rule_id=r.id and greatest(x.period_start,x.event_date)>=eff and (x.status<>'planned' or x.plan_override or coalesce(x.security_amount,0)>0 or x.actual_amount is not null or exists(select from public.cash_flow_event_funding where cash_flow_event_id=x.id))) then raise exception 'protected future events require reconciliation';end if;
 old_state:=jsonb_build_object('rule',to_jsonb(r),'events',(select jsonb_agg(x order by x.id) from public.cash_flow_events x where rule_id=r.id and x.event_date>=eff));
 update public.cash_flow_events set status='cancelled' where rule_id=r.id and event_date>=eff and status='planned';
 if coalesce((a->>'stop')::boolean,false) then
 if a-array['rule_id','effective_from','stop','reason']<>'{}' then raise exception 'stop cannot carry changes';end if;
 update public.cash_flow_rules set end_date=eff-1 where id=r.id; res:=r.id;
 else
 update public.cash_flow_rules set end_date=eff-1,name=r.name||' [до '||(eff-1)::text||' #'||r.id||']' where id=r.id;
 end if;
 end if;
 if res is null then
 r:=jsonb_populate_record(r,a);
 if r.name is null or r.amount is null or r.amount<=0 or r.payment_day is null or r.schedule_type is null or r.schedule_type not in ('weekly','monthly') or r.payment_day not between 1 and (case when r.schedule_type='weekly' then 7 else 31 end) or r.end_date<eff or r.living_budget_exempt is null then raise exception 'invalid schedule, amount, name or Life flag';end if;
 insert into public.cash_flow_rules(name,rule_type,amount,payment_day,start_date,end_date,notes,event_type,schedule_type,account_id,calculation_method,currency,living_budget_exempt)
 values(r.name,'recurring_obligation',r.amount,r.payment_day,eff,r.end_date,r.notes,'expense',r.schedule_type,r.account_id,'fixed_amount','RUB',r.living_budget_exempt) returning id into res;
 if eff<public.finance_business_date(now()) then perform public.generate_cash_flow_events(eff,public.finance_business_date(now()));end if;
 end if;
 select jsonb_build_object('rule',to_jsonb(x),'events',(select jsonb_agg(id order by id) from public.cash_flow_events where rule_id=res)) into new_state from public.cash_flow_rules x where x.id=res;
 else
 if c='create_obligation' then
 if not (a ?& array['description','amount','event_date','period_start','period_end','living_budget_exempt','source_ref']) then raise exception 'missing obligation fields';end if;
 e:=jsonb_populate_record(e,a);
 if e.period_start>e.period_end then raise exception 'invalid period';end if;
 insert into public.cash_flow_events(event_date,event_type,amount,description,account_id,is_planned,is_secured,notes,period_start,period_end,calculation_method,living_budget_exempt,status,source_type,source_key,fulfillment_mode)
 values(e.event_date,'expense',amt,e.description,e.account_id,true,false,e.notes,e.period_start,e.period_end,'fixed_amount',e.living_budget_exempt,'planned','manual','obligation:'||(a->>'source_ref'),'dated_payment') returning id into res;
 else
 select * into strict e from public.cash_flow_events where id=(a->>'event_id')::bigint for update;
 if e.event_type not in ('expense','planned_expense') or e.status='cancelled' or e.liability_id is not null or e.source_type not in ('manual','rule') or e.fulfillment_mode<>'dated_payment' or e.amount<>(a->>'expected_amount')::numeric then raise exception 'unsupported, cancelled or stale event';end if;
 res:=e.id; old_state:=to_jsonb(e);
 select coalesce(sum(f.amount) filter(where f.relation_type='payment'),0),coalesce(sum(f.amount) filter(where f.relation_type='funding'),0),coalesce(sum(f.amount) filter(where b.account_type in ('bank','cash')),0)
 into paid,funded,committed from public.cash_flow_event_funding f join public.transactions tr on tr.id=f.transaction_id join public.accounts b on b.id=tr.from_account_id where f.cash_flow_event_id=res;
 if c='link_payment' then
 select * into strict t from public.transactions where id=(a->>'transaction_id')::bigint for update;
 if amt is null or t.transaction_type<>'expense' or t.currency<>'RUB' or t.occurred_at>now() or (e.living_budget_exempt and t.budget_effect is distinct from 'excluded') or (not e.living_budget_exempt and t.budget_effect is distinct from 'life') or e.status='executed' then raise exception 'incompatible payment';end if;
 insert into public.cash_flow_event_funding(cash_flow_event_id,transaction_id,amount,relation_type,allocation_source) values(res,t.id,amt,'payment','manual');
 elsif c='cancel_obligation' then
 if not a?'reason' or greatest(paid,funded,committed,coalesce(e.security_amount,0),coalesce(e.actual_amount,0))>0 or e.status<>'planned' then raise exception 'reason required; reconcile paid or funded event first';end if;
 update public.cash_flow_events set status='cancelled',notes=concat_ws(E'\n',notes,'Отмена: '||(a->>'reason')) where id=res;
 else
 if c='reconcile_invoice' then
 if amt is null or not (a ?& array['reason','invoice_ref','expected_paid','expected_amount']) or paid<>(a->>'expected_paid')::numeric then raise exception 'invoice reference, reason and matching amounts required';end if;
 if exists(select from public.obligation_log where command=c and args->>'invoice_ref'=a->>'invoice_ref') then raise exception 'duplicate invoice reference';end if;
 elsif paid>0 or e.status in ('executed','partially_executed') then raise exception 'use reconcile_invoice for paid events';end if;
 if coalesce(amt,e.amount)<greatest(paid,funded,committed,e.security_amount,e.actual_amount) or (a?'account_id' and (a->>'account_id')::bigint is distinct from e.account_id and (funded>0 or exists(select from public.cash_flow_event_funding f join public.transactions tr on tr.id=f.transaction_id where f.cash_flow_event_id=res and tr.from_account_id is distinct from (a->>'account_id')::bigint))) then raise exception 'payment or funding conflict';end if;
 e:=jsonb_populate_record(e,a);
 if e.period_start>e.period_end or (a?'period_start')<>(a?'period_end') then raise exception 'invalid period';end if;
 update public.cash_flow_events set amount=e.amount,event_date=e.event_date,period_start=e.period_start,period_end=e.period_end,account_id=e.account_id,description=e.description,notes=e.notes,plan_override=true where id=res;
 end if;
 end if;
 select to_jsonb(public.refresh_cash_flow_event_status(res)) into new_state;
 end if;
 insert into public.obligation_log(request_key,command,args,result_id,before_state,after_state) values(p_key,c,a,res,old_state,new_state);
 return res;
end $function$;
