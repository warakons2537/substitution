// ฝ่ายวิชาการ/ผู้ดูแล: รายงาน Excel / A4 / Word + พิมพ์บันทึกการสอนแทนแทนครู
import { $, $$, esc, toast, todayISO, thDate, thDay, modal } from '../util.js';
import { sb, q, settings } from '../db.js';
import { realTeachers } from '../timetable.js';
import { leavesRange } from '../leaves.js';
import { stats, rangeText, downloadExcel, printReport, downloadWord } from '../report.js';
import { printSubNotes } from '../print.js';
import { pill, hero, bulkBar } from '../gui.js';

const monthRange = (m) => {
  const [y, mm] = m.split('-').map(Number);
  return { from: `${m}-01`, to: `${m}-${String(new Date(y, mm, 0).getDate()).padStart(2, '0')}` };
};

// ดึงทุกแถว (Supabase ส่งได้ครั้งละ 1,000 แถว)
async function fetchRecords(from, to) {
  const out = [];
  for (let i = 0; ; i += 1000) {
    const page = await q(sb.from('sub_records').select('*').eq('status', 'confirmed').gte('sub_date', from).lte('sub_date', to)
      .order('sub_date').order('period').order('id').range(i, i + 999));
    out.push(...page);
    if (page.length < 1000) return out;
  }
}

export async function render(el, ctx) {
  const { tt } = ctx;
  const f = JSON.parse(sessionStorage.getItem('wlsub-report') || 'null') || monthRange(todayISO().slice(0, 7));
  const [recs, s, profiles, leaves] = await Promise.all([fetchRecords(f.from, f.to), settings(), q(sb.rpc('sub_teacher_profiles')),
    leavesRange(ctx.me, f.from, f.to)]);
  const st = stats(recs, realTeachers(tt.data));
  const prof = Object.fromEntries(profiles.map((p) => [p.teacher_name, p]));
  // บันทึกการสอนแทน: 1 แผ่น = ครูที่ลา 1 คน ต่อ 1 วัน
  const groups = [];
  for (const r of recs) {
    let g = groups.find((x) => x.date === r.sub_date && x.name === r.absent_teacher);
    if (!g) { g = { date: r.sub_date, name: r.absent_teacher, leave_type: r.leave_type, recs: [] }; groups.push(g); }
    g.recs.push(r);
  }

  el.innerHTML = `<div class="wl-g">${hero('รายงาน', esc(rangeText(f.from, f.to)))}
    <section class="g-card"><div class="g-pad"><form id="rp-form" class="g-form">
      <label>เดือน<input type="month" id="rp-month" value="${f.from.slice(0, 7)}"></label>
      <label>ตั้งแต่<input type="date" name="from" value="${f.from}" required></label>
      <label>ถึง<input type="date" name="to" value="${f.to}" required></label>
      <div class="g-actions"><button class="g-btn" type="submit">แสดง</button></div>
    </form>
    <p>ครูลา <b>${st.absents.length}</b> คน <b>${st.absentDays}</b> วัน · <b>${recs.length}</b> คาบ (สอนแทน ${st.covered} · ไม่ต้องสอนแทน ${st.none})</p>
    <div class="g-actions"><button class="g-btn" type="button" id="rp-xlsx">ดาวน์โหลด Excel (6 แผ่นงาน)</button>
      <button class="g-btn g-btn-line" type="button" id="rp-print">พิมพ์รายงานสรุป A4</button><button class="g-btn g-btn-line" type="button" id="rp-word">ดาวน์โหลด Word</button></div></div></section>
    <section class="g-card"><div class="g-card-h"><h3>พิมพ์บันทึกการสอนแทนแทนครู</h3></div>
      <div class="g-pad" style="padding-bottom:0"><p class="g-sub">1 แผ่นต่อครูที่ลา 1 คน 1 วัน · ชื่อและตำแหน่งมาจาก "ข้อมูลของฉัน" ของครูคนนั้น</p></div>
      ${groups.length ? `<div class="g-scroll"><table class="g-tbl"><thead><tr><th><input class="g-chk" type="checkbox" id="rp-all" aria-label="เลือกทั้งหมด"></th><th>วันที่</th><th>ครูที่ลา</th><th>ประเภท</th><th>คาบ</th><th>ข้อมูลครู</th><th></th></tr></thead><tbody>
        ${groups.map((g, i) => `<tr data-v="${i}" title="แตะเพื่อดูการสอนแทน"><td><input class="g-chk rp-pick" type="checkbox" value="${i}" aria-label="เลือกรายการ"></td>
          <td class="nowrap">${esc(thDay(g.date))} ${esc(thDate(g.date))}</td><td>${esc(g.name)}</td><td>${esc(g.leave_type)}</td>
          <td>${g.recs.map((r) => r.period).join(', ')}</td>
          <td>${prof[g.name]?.full_name ? pill('approved', 'มี') : pill('pending', 'ยังไม่กรอก (ใช้ชื่อในตารางสอน)')}</td>
          <td><button class="g-btn g-btn-line g-btn-sm" type="button" data-p="${i}">พิมพ์</button></td></tr>`).join('')}
      </tbody></table></div>` : '<p class="g-empty">ไม่มีรายการในช่วงนี้</p>'}</section>
    ${groups.length ? bulkBar('rb', '<button class="g-btn" type="button" id="rp-sel">พิมพ์ที่เลือก</button>') : ''}</div>`;

  const form = $('#rp-form', el);
  $('#rp-month', el).addEventListener('change', (e) => {
    if (!e.target.value) return;
    const r = monthRange(e.target.value); form.elements.from.value = r.from; form.elements.to.value = r.to;
  });
  form.addEventListener('submit', (e) => {
    e.preventDefault();
    const v = Object.fromEntries(new FormData(form).entries());
    if (v.to < v.from) { toast('วันที่สิ้นสุดต้องไม่ก่อนวันที่เริ่ม', 'err'); return; }
    sessionStorage.setItem('wlsub-report', JSON.stringify(v)); render(el, ctx);
  });
  $('#rp-xlsx', el).addEventListener('click', async (e) => {
    e.target.disabled = true;
    try { await downloadExcel(st, f.from, f.to, tt, leaves); } catch (err) { toast(`สร้าง Excel ไม่ได้: ${err.message}`, 'err'); }
    e.target.disabled = false;
  });
  $('#rp-print', el).addEventListener('click', () => printReport(st, f.from, f.to, tt, s));
  $('#rp-word', el).addEventListener('click', () => downloadWord(st, f.from, f.to, tt, s));

  const job = (idx) => idx.map((i) => { const g = groups[i];
    return { ...g, teacher: { full_name: prof[g.name]?.full_name || g.name, position_short: prof[g.name]?.position_short || '' } }; });
  const picks = () => $$('.rp-pick:checked', el).map((c) => +c.value);
  const sync = () => { const bar = $('#rb-bulk', el); if (bar) { const n = picks().length; bar.hidden = !n; $('#rb-n', el).textContent = n; } };
  $('#rb-clear', el)?.addEventListener('click', () => { $$('.rp-pick, #rp-all', el).forEach((c) => { c.checked = false; }); sync(); });
  $('#rp-all', el)?.addEventListener('change', (e) => { $$('.rp-pick', el).forEach((c) => { c.checked = e.target.checked; }); sync(); });
  $$('.rp-pick', el).forEach((c) => c.addEventListener('change', sync));
  $('#rp-sel', el)?.addEventListener('click', () => printSubNotes(job(picks())));
  $$('[data-p]', el).forEach((b) => b.addEventListener('click', () => printSubNotes(job([+b.dataset.p]))));
  // แตะแถว: เปิดดูการสอนแทนที่จัดไว้ของวันนั้น (ดูบนมือถือได้ ไม่ต้องพิมพ์)
  $$('tr[data-v]', el).forEach((tr) => tr.addEventListener('click', async (e) => {
    if (e.target.closest('input,button,label')) return;
    const i = +tr.dataset.v;
    const g = groups[i];
    const rows = [...g.recs].sort((a, b) => a.period - b.period).map((r) => {
      const ack = r.substitute_teacher && 'ack_at' in r
        ? (r.ack_at ? pill('approved', 'รับทราบแล้ว') : pill('pending', 'รอรับทราบ')) : '';
      return `<div class="g-row g-subrow"><span class="g-period">คาบ ${esc(r.period)}</span>
        <div class="g-subinfo"><b>${esc(r.subject || '-')}</b>${r.grade ? ` · ${esc(r.grade)}` : ''}
          <div>${r.substitute_teacher ? `สอนแทนโดย <b>${esc(r.substitute_teacher)}</b>` : 'ไม่ต้องสอนแทน'} ${ack}</div>
          ${r.note ? `<div class="g-sub">หมายเหตุ: ${esc(r.note)}</div>` : ''}</div></div>`;
    }).join('');
    const ok = await modal(`${thDay(g.date)} ${thDate(g.date)} · ${g.name}`,
      `<p class="g-sub">${esc(g.leave_type || '')}</p>${rows}`, { okText: 'พิมพ์', cancelText: 'ปิด' });
    if (ok) printSubNotes(job([i]));
  }));
}
