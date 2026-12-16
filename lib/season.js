const CLOSING_DATE_KST = '2026-12-25';

export function isGameClosed(now = new Date()) {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Asia/Seoul',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).formatToParts(now);
  const values = Object.fromEntries(parts.map((part) => [part.type, part.value]));
  const todayKst = `${values.year}-${values.month}-${values.day}`;
  return todayKst >= CLOSING_DATE_KST;
}
