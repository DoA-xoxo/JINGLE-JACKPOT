import { getSupabaseAdmin, createUserSession, jsonError, verifyPortalPassword } from '@/lib/server';

export const runtime = 'nodejs';

export async function POST(request) {
  try {
    const { nickname, password } = await request.json();
    const name = String(nickname || '').trim();
    if (!name || typeof password !== 'string' || password.length > 128) return jsonError('포털 닉네임과 비밀번호를 입력해 주세요.');
    const supabase = getSupabaseAdmin();
    const { data: profile, error } = await supabase.from('rpg_profiles')
      .select('id,band_nickname,faction,status,password_hash,password_salt')
      .eq('band_nickname_normalized', name.toLowerCase()).maybeSingle();
    if (error) throw error;
    if (!profile || profile.status !== 'active' || !profile.password_hash || !verifyPortalPassword(password, profile.password_salt, profile.password_hash)) {
      return jsonError('포털 닉네임 또는 비밀번호가 올바르지 않습니다.', 401);
    }
    await createUserSession({ id: profile.id, nickname: profile.band_nickname, faction: profile.faction });
    return Response.json({ user: { nickname: profile.band_nickname } });
  } catch (error) {
    console.error('HODO Portal login failed:', error);
    return jsonError('포털 로그인에 실패했습니다.', 500);
  }
}
