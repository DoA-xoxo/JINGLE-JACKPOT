import { getSupabaseAdmin, getUserId, jsonError } from '@/lib/server';
import { isGameClosed } from '@/lib/season';

export const runtime = 'nodejs';
export const dynamic = 'force-dynamic';

export async function POST(request) {
  try {
    if (isGameClosed()) return jsonError('현재는 운영 시간이 아닙니다. 매일 오후 8시부터 자정까지 이용할 수 있습니다.', 403);
    const senderId = await getUserId();
    if (!senderId) return jsonError('로그인이 필요합니다.', 401);

    const body = await request.json();
    const nickname = String(body.nickname || '').trim();
    const amountText = String(body.amount ?? '');
    if (!nickname || nickname.length > 30) return jsonError('받는 사람의 포털 닉네임을 입력해 주세요.');
    if (!/^[0-9]+$/.test(amountText)) return jsonError('양도할 별사탕 수량을 숫자로 입력해 주세요.');
    const amount = Number(amountText);
    if (!Number.isSafeInteger(amount) || amount < 1 || amount > 1000) return jsonError('양도 수량은 1~1,000개로 입력해 주세요.');

    const supabase = getSupabaseAdmin();
    const { data: recipient, error: recipientError } = await supabase.from('rpg_profiles')
      .select('id,band_nickname,status,password_hash')
      .eq('band_nickname_normalized', nickname.toLowerCase()).maybeSingle();
    if (recipientError) throw recipientError;
    if (!recipient || recipient.status !== 'active' || !recipient.password_hash) return jsonError('해당 닉네임의 포털 회원을 찾을 수 없습니다.', 404);
    if (recipient.id === senderId) return jsonError('자기 자신에게는 별사탕을 양도할 수 없습니다.');

    const { data, error } = await supabase.rpc('transfer_jingle_star_candy', {
      p_sender_profile_id: senderId,
      p_recipient_profile_id: recipient.id,
      p_amount: amount,
      p_idempotency_key: String(body.requestId || ''),
    });
    if (error) {
      const message = error.message || '별사탕 양도에 실패했습니다.';
      const status = /별사탕이 부족|하루 양도|양도 가능 횟수|한도는 총|양도 금액이 너무 적/.test(message) ? 409 : 400;
      return jsonError(message, status);
    }
    return Response.json(data, { headers: { 'Cache-Control': 'no-store' } });
  } catch (error) {
    console.error('Jingle Jackpot star-candy transfer failed:', error);
    return jsonError('별사탕 양도를 처리하지 못했습니다.', 500);
  }
}
