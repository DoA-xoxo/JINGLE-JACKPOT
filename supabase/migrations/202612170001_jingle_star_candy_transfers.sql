-- Daily player-to-player star-candy transfers for JINGLE JACKPOT.
-- Limits are per sender, per KST calendar day. The entered amount is debited
-- from the sender; the recipient receives 90%, with the 10% fee rounded up.

ALTER TABLE public.rpg_wallet_transactions
  DROP CONSTRAINT IF EXISTS rpg_wallet_transactions_transaction_type_check;

ALTER TABLE public.rpg_wallet_transactions
  ADD CONSTRAINT rpg_wallet_transactions_transaction_type_check
  CHECK (transaction_type = ANY (ARRAY[
    'admin_grant'::text, 'admin_deduct'::text, 'shop_purchase'::text,
    'advent_reward'::text, 'quiz_reward'::text, 'lottery_reward'::text,
    'faction_contribution'::text, 'faction_sabotage'::text,
    'jingle_game_bet'::text, 'jingle_game_payout'::text,
    'transfer_sent'::text, 'transfer_received'::text, 'transfer_fee'::text
  ]));

CREATE TABLE IF NOT EXISTS public.jingle_star_candy_transfers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  sender_profile_id uuid NOT NULL REFERENCES public.rpg_profiles(id),
  recipient_profile_id uuid NOT NULL REFERENCES public.rpg_profiles(id),
  amount bigint NOT NULL CHECK (amount > 0),
  fee bigint NOT NULL CHECK (fee >= 0),
  received_amount bigint NOT NULL CHECK (received_amount > 0),
  idempotency_key text NOT NULL UNIQUE,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (sender_profile_id <> recipient_profile_id),
  CHECK (amount = fee + received_amount)
);

CREATE INDEX IF NOT EXISTS jingle_star_candy_transfers_sender_day_idx
  ON public.jingle_star_candy_transfers (sender_profile_id, created_at DESC);

ALTER TABLE public.jingle_star_candy_transfers ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.jingle_star_candy_transfers FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT ON TABLE public.jingle_star_candy_transfers TO service_role;

CREATE OR REPLACE FUNCTION public.transfer_jingle_star_candy(
  p_sender_profile_id uuid,
  p_recipient_profile_id uuid,
  p_amount bigint,
  p_idempotency_key text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public'
AS $$
DECLARE
  v_sender public.rpg_profiles%ROWTYPE;
  v_recipient public.rpg_profiles%ROWTYPE;
  v_sender_balance bigint;
  v_recipient_balance bigint;
  v_today_start timestamptz;
  v_transfer_count integer;
  v_transfer_total bigint;
  v_fee bigint;
  v_received bigint;
  v_existing public.jingle_star_candy_transfers%ROWTYPE;
  v_transfer_id uuid;
BEGIN
  IF p_sender_profile_id IS NULL OR p_recipient_profile_id IS NULL
     OR p_sender_profile_id = p_recipient_profile_id THEN
    RAISE EXCEPTION '보내는 계정과 받는 계정을 확인해 주세요.';
  END IF;
  IF p_amount IS NULL OR p_amount < 1 OR p_amount > 1000 THEN
    RAISE EXCEPTION '한 번에 양도할 별사탕은 1~1,000개로 입력해 주세요.';
  END IF;
  IF p_idempotency_key IS NULL OR length(p_idempotency_key) < 16 OR length(p_idempotency_key) > 180 THEN
    RAISE EXCEPTION '요청 식별자가 올바르지 않습니다.';
  END IF;

  -- Serialize all outgoing transfers from this sender, including simultaneous requests.
  PERFORM pg_advisory_xact_lock(hashtextextended(p_sender_profile_id::text, 741903));

  SELECT * INTO v_existing
    FROM public.jingle_star_candy_transfers
    WHERE idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF v_existing.sender_profile_id <> p_sender_profile_id
       OR v_existing.recipient_profile_id <> p_recipient_profile_id
       OR v_existing.amount <> p_amount THEN
      RAISE EXCEPTION '이미 사용된 요청 식별자입니다.';
    END IF;
    SELECT star_candy INTO v_sender_balance FROM public.rpg_wallets WHERE profile_id = p_sender_profile_id;
    RETURN jsonb_build_object(
      'ok', true, 'duplicate', true, 'transferId', v_existing.id,
      'amount', v_existing.amount, 'fee', v_existing.fee,
      'receivedAmount', v_existing.received_amount,
      'balance', coalesce(v_sender_balance, 0)
    );
  END IF;

  SELECT * INTO v_sender FROM public.rpg_profiles WHERE id = p_sender_profile_id;
  SELECT * INTO v_recipient FROM public.rpg_profiles WHERE id = p_recipient_profile_id;
  IF v_sender.id IS NULL OR v_sender.status <> 'active' OR NOT coalesce(v_sender.password_hash <> '', false) THEN
    RAISE EXCEPTION '보내는 포털 계정을 확인할 수 없습니다.';
  END IF;
  IF v_recipient.id IS NULL OR v_recipient.status <> 'active' OR NOT coalesce(v_recipient.password_hash <> '', false) THEN
    RAISE EXCEPTION '받는 포털 계정을 찾을 수 없습니다.';
  END IF;

  v_today_start := date_trunc('day', now() AT TIME ZONE 'Asia/Seoul') AT TIME ZONE 'Asia/Seoul';
  SELECT count(*)::integer, coalesce(sum(amount), 0)::bigint
    INTO v_transfer_count, v_transfer_total
    FROM public.jingle_star_candy_transfers
    WHERE sender_profile_id = p_sender_profile_id
      AND created_at >= v_today_start;

  IF v_transfer_count >= 5 THEN
    RAISE EXCEPTION '하루 양도 가능 횟수(5회)를 모두 사용했습니다.';
  END IF;
  IF v_transfer_total + p_amount > 1000 THEN
    RAISE EXCEPTION '하루 양도 한도는 총 1,000개입니다. 오늘 남은 양도 가능 수량: %개.', greatest(0, 1000 - v_transfer_total);
  END IF;

  -- Lock both wallets in a stable order to avoid deadlocks.
  INSERT INTO public.rpg_wallets(profile_id, star_candy)
    VALUES (p_sender_profile_id, 0), (p_recipient_profile_id, 0)
    ON CONFLICT (profile_id) DO NOTHING;
  PERFORM 1 FROM public.rpg_wallets
    WHERE profile_id IN (p_sender_profile_id, p_recipient_profile_id)
    ORDER BY profile_id FOR UPDATE;

  SELECT star_candy INTO v_sender_balance FROM public.rpg_wallets WHERE profile_id = p_sender_profile_id;
  IF v_sender_balance < p_amount THEN
    RAISE EXCEPTION '별사탕이 부족합니다. 현재 잔액: %개.', v_sender_balance;
  END IF;

  v_fee := ceil(p_amount * 0.10)::bigint;
  v_received := p_amount - v_fee;
  IF v_received < 1 THEN RAISE EXCEPTION '양도 금액이 너무 적습니다.'; END IF;

  UPDATE public.rpg_wallets
    SET star_candy = star_candy - p_amount, updated_at = now()
    WHERE profile_id = p_sender_profile_id
    RETURNING star_candy INTO v_sender_balance;
  UPDATE public.rpg_wallets
    SET star_candy = star_candy + v_received, updated_at = now()
    WHERE profile_id = p_recipient_profile_id
    RETURNING star_candy INTO v_recipient_balance;

  INSERT INTO public.jingle_star_candy_transfers(
    sender_profile_id, recipient_profile_id, amount, fee, received_amount, idempotency_key
  ) VALUES (
    p_sender_profile_id, p_recipient_profile_id, p_amount, v_fee, v_received, p_idempotency_key
  ) RETURNING id INTO v_transfer_id;

  INSERT INTO public.rpg_wallet_transactions(profile_id, amount, balance_after, transaction_type, description)
  VALUES
    (p_sender_profile_id, -v_received, v_sender_balance + v_fee, 'transfer_sent',
      'JINGLE JACKPOT 별사탕 양도 · 받는 사람: ' || v_recipient.band_nickname || ' · 수령액 ' || v_received || '개'),
    (p_recipient_profile_id, v_received, v_recipient_balance, 'transfer_received',
      'JINGLE JACKPOT 별사탕 수령 · 보내는 사람: ' || v_sender.band_nickname || ' · 수령 ' || v_received || '개'),
    (p_sender_profile_id, -v_fee, v_sender_balance, 'transfer_fee',
      'JINGLE JACKPOT 별사탕 양도 수수료 ' || v_fee || '개');

  RETURN jsonb_build_object(
    'ok', true, 'duplicate', false, 'transferId', v_transfer_id,
    'amount', p_amount, 'fee', v_fee, 'receivedAmount', v_received,
    'balance', v_sender_balance,
    'recipientNickname', v_recipient.band_nickname,
    'sentCount', v_transfer_count + 1,
    'sentTotal', v_transfer_total + p_amount,
    'remainingCount', greatest(0, 4 - v_transfer_count),
    'remainingAmount', greatest(0, 1000 - v_transfer_total - p_amount)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.transfer_jingle_star_candy(uuid, uuid, bigint, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.transfer_jingle_star_candy(uuid, uuid, bigint, text) TO service_role;
NOTIFY pgrst, 'reload schema';
