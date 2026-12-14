// ตารางสอน (ครูทุกคน): ดูตารางของครูหรือของชั้นจากตารางสอนที่ใช้อยู่ · แสดงทีละวันแบบการ์ด อ่านง่ายบนมือถือ
import { $, $$, esc, todayISO, dowIndex } from '../util.js';
import { settingsCached, periodTime } from '../db.js';
import { realTeachers, gradeLabel } from '../timetable.js';
import { hero } from '../gui.js';

const KEY = 'wlsub-tt';   // จำตัวเลือกล่าสุด (ครู/ชั้น + วัน) ระหว่างเปลี่ยนหน้า

export async function render(el, ctx) {
  const { me, tt } = ctx;
  const data = tt.data;
  const days = data.days || [];
  const periods = Number(data.periods) || Math.max(0, ...data.slots.map((s) => s.p));
  const set = await settingsCached();
  const teachers = realTeachers(data);
  const used = new Set(data.slots.flatMap((s) => s.grades));
  const grades = [...new Set([...(data.grades || []).map(String).filter((g) => used.has(g)), ...used])];

  let saved = {};
  try { saved = JSON.parse(sessionStorage.getItem(KEY) || 'null') || {}; } catch { /* */ }
  const valid = (v) => (v?.startsWith('t:') && teachers.includes(v.slice(2))) || (v?.startsWith('g:') && grades.includes(v.slice(2)));
  let who = valid(saved.who) ? saved.who
    : me.teacher && teachers.includes(me.teacher) ? `t:${me.teacher}` : teachers[0] ? `t:${teachers[0]}` : `g:${grades[0] || ''}`;
  const todayIdx = dowIndex(todayISO());
  let day = Number.isInteger(saved.day) && saved.day >= 0 && saved.day < days.length ? saved.day : Math.max(0, todayIdx);

  el.innerHTML = `<div class="wl-g">${hero('ตารางสอน', `ปีการศึกษา ${esc(tt.academic_year)} ภาคเรียนที่ ${esc(tt.term)}`)}
    <section class="g-card"><div class="g-pad"><div class="g-form">
      <label>ดูตารางของ<select id="tv-who">
        <optgroup label="ครู">${teachers.map((t) => `<option value="t:${esc(t)}">${esc(t)}${t === me.teacher ? ' (ฉัน)' : ''}</option>`).join('')}</optgroup>
        ${grades.length ? `<optgroup label="ชั้น">${grades.map((g) => `<option value="g:${esc(g)}">${esc(g)}</option>`).join('')}</optgroup>` : ''}
      </select></label></div>
      <div class="g-chips" role="group" aria-label="เลือกวัน" style="margin-top:12px">${days.map((d, i) => `<button class="g-chip" type="button" data-day="${i}">${esc(d)}${i === todayIdx ? ' (วันนี้)' : ''}</button>`).join('')}</div>
    </div></section>
    <section class="g-card" id="tv-list"></section></div>`;

  const draw = () => {
    try { sessionStorage.setItem(KEY, JSON.stringify({ who, day })); } catch { /* */ }
    $('#tv-who', el).value = who;
    $$('[data-day]', el).forEach((b) => b.setAttribute('aria-pressed', String(+b.dataset.day === day)));
    const isT = who.startsWith('t:'); const name = who.slice(2);
    const mine = data.slots.filter((s) => s.d === day && (isT ? s.teachers.includes(name) : s.grades.includes(name)));
    const rows = [];
    for (let p = 1; p <= periods; p += 1) {
      const at = mine.filter((s) => s.p === p);
      const time = periodTime(set, p);
      const info = at.length ? at.map((s) => `<b>${esc(s.subject)}</b><span class="g-sub">${esc(isT ? gradeLabel(s) : s.teachers.join(', '))}</span>`).join('')
        : '<span class="g-sub">ว่าง</span>';
      rows.push(`<div class="g-row g-subrow"><span class="g-period"><b class="num">คาบ ${p}</b>${time ? `<small class="num">${time} น.</small>` : ''}</span><span class="g-subinfo">${info}</span></div>`);
    }
    $('#tv-list', el).innerHTML = `<div class="g-card-h"><h3>${esc(days[day] || '')} · ${esc(name)}</h3></div>${rows.join('')}`;
  };
  $('#tv-who', el).addEventListener('change', (e) => { who = e.target.value; draw(); });
  $$('[data-day]', el).forEach((b) => b.addEventListener('click', () => { day = +b.dataset.day; draw(); }));
  draw();
}
