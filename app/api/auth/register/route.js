import { jsonError } from '@/lib/server';

export async function POST() {
  return jsonError('JINGLE JACKPOT은 HODO 포털 계정으로만 이용할 수 있습니다. 포털에서 먼저 계정을 만들어 주세요.', 403);
}
