const CLOSING_DATE_KST = '2026-12-25';

export function isGameClosed(now = new Date()) {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Asia/Seoul',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
    hour: '2-digit',
    minute: '2-digit',
    hourCycle: 'h23',
  }).formatToParts(now);
  const values = Object.fromEntries(parts.map((part) => [part.type, part.value]));
  const todayKst = `${values.year}-${values.month}-${values.day}`;
  const minutesNow = Number(values.hour) * 60 + Number(values.minute);
  const outsideOperatingHours = minutesNow < 20 * 60;

  return todayKst >= CLOSING_DATE_KST || outsideOperatingHours;
}
