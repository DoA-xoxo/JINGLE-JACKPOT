import { getSupabaseAdmin, getUserId, jsonError } from '@/lib/server';
import { isGameClosed } from '@/lib/season';

export async function GET() {
  try {
    const profileId = await getUserId();
    if (!profileId) return Response.json({ user: null, gameClosed: isGameClosed() });
    const supabase = getSupabaseAdmin();
    const { data: profile, error } = await supabase.from('rpg_profiles')
      .select('id,band_nickname,faction,status,password_hash').eq('id', profileId).maybeSingle();
    if (error) throw error;
    if (!profile || profile.status !== 'active' || !profile.password_hash) return Response.json({ user: null, gameClosed: isGameClosed() });
    const { data: wallet, error: walletError } = await supabase.from('rpg_wallets')
      .select('star_candy').eq('profile_id', profileId).maybeSingle();
    if (walletError) throw walletError;
    return Response.json({ user: { nickname: profile.band_nickname, faction: profile.faction, points: Number(wallet?.star_candy ?? 0) }, gameClosed: isGameClosed() });
  } catch (error) {
    console.error('Jingle profile lookup failed:', error);
    return jsonError('포털 계정 정보를 불러오지 못했습니다.', 500);
  }
}
