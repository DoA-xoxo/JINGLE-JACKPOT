-- JINGLE JACKPOT now uses HODO Portal profiles and star-candy wallets.
-- Existing Jingle game tables were verified empty before changing their owner key.
-- No event_users, user_profiles, point_wallets, or point_transactions rows are deleted.

ALTER TABLE public.rpg_wallet_transactions
  DROP CONSTRAINT IF EXISTS rpg_wallet_transactions_transaction_type_check;
ALTER TABLE public.rpg_wallet_transactions
  ADD CONSTRAINT rpg_wallet_transactions_transaction_type_check
  CHECK (transaction_type = ANY (ARRAY[
    'admin_grant'::text, 'admin_deduct'::text, 'shop_purchase'::text,
    'advent_reward'::text, 'quiz_reward'::text, 'lottery_reward'::text, 'faction_contribution'::text,
    'faction_sabotage'::text, 'jingle_game_bet'::text, 'jingle_game_payout'::text
  ]));

ALTER TABLE public.jingle_game_rounds RENAME COLUMN account_id TO profile_id;
ALTER TABLE public.jingle_game_rounds DROP CONSTRAINT IF EXISTS jingle_game_rounds_game_code_check;
ALTER TABLE public.jingle_game_rounds ADD CONSTRAINT jingle_game_rounds_game_code_check CHECK (game_code IN ('santas-slot','cursed-gift','frozen-roulette','reindeer-race','last-candle','odd-even'));
ALTER TABLE public.jingle_candle_sessions RENAME COLUMN account_id TO profile_id;
ALTER TABLE public.jingle_candle_actions RENAME COLUMN account_id TO profile_id;

DROP FUNCTION IF EXISTS public.play_jingle_game(uuid,text,bigint,bigint,jsonb,text);
DROP FUNCTION IF EXISTS public.play_jingle_candle_step(uuid,text,uuid,bigint,boolean,text);

CREATE OR REPLACE FUNCTION public.jingle_change_star_candy(
  p_profile_id uuid, p_delta bigint, p_transaction_type text,
  p_description text, p_idempotency_key text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $$
DECLARE v_balance bigint;
BEGIN
  IF p_profile_id IS NULL OR p_delta = 0 THEN RAISE EXCEPTION '회원과 별사탕 금액을 확인해 주세요.'; END IF;
  IF p_transaction_type NOT IN ('jingle_game_bet','jingle_game_payout') THEN RAISE EXCEPTION '잘못된 거래 유형입니다.'; END IF;
  IF EXISTS (SELECT 1 FROM public.rpg_wallet_transactions WHERE profile_id = p_profile_id AND description LIKE '%' || '[JINGLE:' || p_idempotency_key || ']') THEN
    SELECT star_candy INTO v_balance FROM public.rpg_wallets WHERE profile_id=p_profile_id;
    RETURN jsonb_build_object('ok',true,'duplicate',true,'balance',coalesce(v_balance,0));
  END IF;
  INSERT INTO public.rpg_wallets(profile_id,star_candy) VALUES(p_profile_id,0) ON CONFLICT(profile_id) DO NOTHING;
  SELECT star_candy INTO v_balance FROM public.rpg_wallets WHERE profile_id=p_profile_id FOR UPDATE;
  IF v_balance + p_delta < 0 THEN RAISE EXCEPTION '별사탕이 부족합니다. 현재 잔액: %',v_balance; END IF;
  UPDATE public.rpg_wallets SET star_candy=star_candy+p_delta,updated_at=now()
    WHERE profile_id=p_profile_id RETURNING star_candy INTO v_balance;
  INSERT INTO public.rpg_wallet_transactions(profile_id,amount,balance_after,transaction_type,description)
    VALUES(p_profile_id,p_delta,v_balance,p_transaction_type,p_description || ' [JINGLE:' || p_idempotency_key || ']');
  RETURN jsonb_build_object('ok',true,'duplicate',false,'balance',v_balance);
END; $$;

CREATE OR REPLACE FUNCTION public.play_jingle_game(
  p_profile_id uuid, p_game_code text, p_wager bigint, p_payout bigint,
  p_outcome jsonb, p_idempotency_key text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $$
DECLARE v_existing public.jingle_game_rounds%ROWTYPE; v_balance bigint; v_round_id uuid;
BEGIN
  IF p_profile_id IS NULL THEN RAISE EXCEPTION '로그인이 필요합니다.'; END IF;
  IF p_game_code NOT IN ('santas-slot','cursed-gift','frozen-roulette','reindeer-race','odd-even') THEN RAISE EXCEPTION '지원하지 않는 게임입니다.'; END IF;
  IF p_wager < 1 OR p_payout < 0 OR p_idempotency_key IS NULL THEN RAISE EXCEPTION '베팅 금액 또는 요청 식별자를 확인해 주세요.'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(p_profile_id::text,741902));
  SELECT * INTO v_existing FROM public.jingle_game_rounds WHERE idempotency_key=p_idempotency_key;
  IF FOUND THEN
    IF v_existing.profile_id<>p_profile_id OR v_existing.game_code<>p_game_code OR v_existing.wager<>p_wager THEN RAISE EXCEPTION '이미 사용된 요청 식별자입니다.'; END IF;
    SELECT star_candy INTO v_balance FROM public.rpg_wallets WHERE profile_id=p_profile_id;
    RETURN jsonb_build_object('ok',true,'duplicate',true,'round_id',v_existing.id,'wager',v_existing.wager,'payout',v_existing.payout,'balance',coalesce(v_balance,0),'outcome',v_existing.outcome);
  END IF;
  PERFORM public.jingle_change_star_candy(p_profile_id,-p_wager,'jingle_game_bet','[JINGLE:BET] '||p_game_code||' wager '||p_idempotency_key,p_idempotency_key||':bet');
  IF p_payout>0 THEN
    PERFORM public.jingle_change_star_candy(p_profile_id,p_payout,'jingle_game_payout','[JINGLE:PAYOUT] '||p_game_code||' payout '||p_idempotency_key,p_idempotency_key||':payout');
  END IF;
  INSERT INTO public.jingle_game_rounds(profile_id,game_code,wager,payout,outcome,idempotency_key)
    VALUES(p_profile_id,p_game_code,p_wager,p_payout,coalesce(p_outcome,'{}'::jsonb),p_idempotency_key)
    RETURNING id INTO v_round_id;
  SELECT star_candy INTO v_balance FROM public.rpg_wallets WHERE profile_id=p_profile_id;
  RETURN jsonb_build_object('ok',true,'duplicate',false,'round_id',v_round_id,'wager',p_wager,'payout',p_payout,'balance',coalesce(v_balance,0),'outcome',coalesce(p_outcome,'{}'::jsonb));
END; $$;

CREATE OR REPLACE FUNCTION public.play_jingle_candle_step(
  p_profile_id uuid,p_action text,p_session_id uuid,p_wager bigint,p_success boolean,p_idempotency_key text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $$
DECLARE
  v_session public.jingle_candle_sessions%ROWTYPE; v_cached jsonb; v_balance bigint;
  v_payout bigint:=0; v_stage integer; v_status text; v_outcome jsonb; v_response jsonb; v_multiplier numeric;
BEGIN
  IF p_profile_id IS NULL OR p_idempotency_key IS NULL OR length(p_idempotency_key)<16 THEN RAISE EXCEPTION '요청 정보를 확인해 주세요.'; END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(p_profile_id::text,741902));
  SELECT response INTO v_cached FROM public.jingle_candle_actions WHERE idempotency_key=p_idempotency_key;
  IF FOUND THEN RETURN v_cached; END IF;

  IF p_action='start' THEN
    IF p_session_id IS NULL OR p_wager<1 OR p_success IS NULL THEN RAISE EXCEPTION '베팅 정보를 확인해 주세요.'; END IF;
    IF EXISTS(SELECT 1 FROM public.jingle_candle_sessions WHERE id=p_session_id) THEN RAISE EXCEPTION '이미 사용된 촛불 라운드입니다.'; END IF;
    PERFORM public.jingle_change_star_candy(p_profile_id,-p_wager,'jingle_game_bet','[JINGLE:BET] last-candle wager '||p_idempotency_key,p_idempotency_key||':bet');
    v_stage:=CASE WHEN p_success THEN 1 ELSE 0 END; v_status:=CASE WHEN p_success THEN 'active' ELSE 'lost' END;
    INSERT INTO public.jingle_candle_sessions(id,profile_id,wager,stage,status,start_key) VALUES(p_session_id,p_profile_id,p_wager,v_stage,v_status,p_idempotency_key);
    SELECT star_candy INTO v_balance FROM public.rpg_wallets WHERE profile_id=p_profile_id;
    v_outcome:=jsonb_build_object('stage',v_stage,'attempts',1,'success',p_success);
    IF NOT p_success THEN
      INSERT INTO public.jingle_game_rounds(profile_id,game_code,wager,payout,outcome,idempotency_key)
      VALUES(p_profile_id,'last-candle',p_wager,0,v_outcome,'jingle:candle:round:'||p_session_id::text);
    END IF;
    v_response:=jsonb_build_object('sessionId',p_session_id,'status',v_status,'stage',v_stage,'wager',p_wager,'payout',0,'balance',coalesce(v_balance,0),'outcome',v_outcome);
  ELSE
    IF p_session_id IS NULL OR p_action NOT IN ('continue','stop') THEN RAISE EXCEPTION '촛불 진행 요청이 올바르지 않습니다.'; END IF;
    SELECT * INTO v_session FROM public.jingle_candle_sessions WHERE id=p_session_id AND profile_id=p_profile_id FOR UPDATE;
    IF NOT FOUND OR v_session.status<>'active' THEN RAISE EXCEPTION '진행 중인 촛불 라운드를 찾을 수 없습니다.'; END IF;
    v_stage:=v_session.stage; v_status:=v_session.status;
    IF p_action='continue' THEN
      IF v_stage>=5 OR p_success IS NULL THEN RAISE EXCEPTION '더 진행할 수 없는 촛불 라운드입니다.'; END IF;
      IF p_success THEN
        v_stage:=v_stage+1;
        IF v_stage=5 THEN v_multiplier:=3.0; v_payout:=floor(v_session.wager*v_multiplier)::bigint; v_status:='completed'; END IF;
      ELSE v_status:='lost'; END IF;
    ELSE
      v_multiplier:=CASE v_stage WHEN 1 THEN 1.15 WHEN 2 THEN 1.45 WHEN 3 THEN 1.85 WHEN 4 THEN 2.4 WHEN 5 THEN 3.0 ELSE 0 END;
      v_payout:=floor(v_session.wager*v_multiplier)::bigint; v_status:='completed';
    END IF;
    IF v_payout>0 THEN
      PERFORM public.jingle_change_star_candy(p_profile_id,v_payout,'jingle_game_payout','[JINGLE:PAYOUT] last-candle payout '||p_idempotency_key,p_idempotency_key||':payout');
    END IF;
    UPDATE public.jingle_candle_sessions SET stage=v_stage,status=v_status,payout=v_payout,updated_at=now() WHERE id=p_session_id;
    v_outcome:=jsonb_build_object('stage',v_stage,'attempts',CASE WHEN p_action='continue' AND NOT p_success THEN v_stage+1 ELSE v_stage END,'success',v_status='completed');
    IF v_status<>'active' THEN
      INSERT INTO public.jingle_game_rounds(profile_id,game_code,wager,payout,outcome,idempotency_key)
      VALUES(p_profile_id,'last-candle',v_session.wager,v_payout,v_outcome,'jingle:candle:round:'||p_session_id::text);
    END IF;
    SELECT star_candy INTO v_balance FROM public.rpg_wallets WHERE profile_id=p_profile_id;
    v_response:=jsonb_build_object('sessionId',p_session_id,'status',v_status,'stage',v_stage,'wager',v_session.wager,'payout',v_payout,'balance',coalesce(v_balance,0),'outcome',v_outcome);
  END IF;
  INSERT INTO public.jingle_candle_actions(idempotency_key,profile_id,session_id,response) VALUES(p_idempotency_key,p_profile_id,p_session_id,v_response);
  RETURN v_response;
END; $$;

CREATE OR REPLACE FUNCTION public.get_jingle_leaderboards()
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path TO 'public'
AS $$
WITH totals AS (
 SELECT profile_id,sum(payout)::bigint AS total_winnings,max(payout)::bigint AS biggest_win
 FROM public.jingle_game_rounds GROUP BY profile_id
), lucky AS (
 SELECT p.band_nickname AS nickname,t.total_winnings FROM totals t JOIN public.rpg_profiles p ON p.id=t.profile_id
 ORDER BY t.total_winnings DESC,p.band_nickname ASC LIMIT 10
), jackpot AS (
 SELECT p.band_nickname AS nickname,t.biggest_win FROM totals t JOIN public.rpg_profiles p ON p.id=t.profile_id
 ORDER BY t.biggest_win DESC,p.band_nickname ASC LIMIT 10
)
SELECT jsonb_build_object(
 'luckyStar',coalesce((SELECT jsonb_agg(jsonb_build_object('nickname',nickname,'winnings',total_winnings)) FROM lucky),'[]'::jsonb),
 'biggestJackpot',coalesce((SELECT jsonb_agg(jsonb_build_object('nickname',nickname,'winnings',biggest_win)) FROM jackpot),'[]'::jsonb)
); $$;

REVOKE ALL ON FUNCTION public.jingle_change_star_candy(uuid,bigint,text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.play_jingle_game(uuid,text,bigint,bigint,jsonb,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.play_jingle_candle_step(uuid,text,uuid,bigint,boolean,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.get_jingle_leaderboards() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.jingle_change_star_candy(uuid,bigint,text,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.play_jingle_game(uuid,text,bigint,bigint,jsonb,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.play_jingle_candle_step(uuid,text,uuid,bigint,boolean,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_jingle_leaderboards() TO service_role;
NOTIFY pgrst,'reload schema';
