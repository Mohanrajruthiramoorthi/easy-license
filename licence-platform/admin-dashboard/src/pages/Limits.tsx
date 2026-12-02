import { useState } from 'react';
import { Field, Form, PageHead, toast } from '../ui';
import { Data } from './data';
import { cmd, effectiveLimit, fmtDate, limitText } from '../lib';

const num = (v: string) => (v.trim() === '' ? null : Number(v));
const isWhole = (v: string) => v.trim() === '' || /^[0-9]+$/.test(v.trim());

/** App owner: overall limits. Per-business and per-person overrides are set on the business and on the person. */
export function LimitsPage({ d, reload }: { d: Data; reload: () => void }) {
  const s = d.settings;
  const [f, setF] = useState({
    max_businesses_per_person: s?.max_businesses_per_person?.toString() ?? '',
    max_staff_per_business: s?.max_staff_per_business?.toString() ?? '',
    trial_days: s?.trial_days?.toString() ?? '14',
    register_attempts_per_hour: s?.register_attempts_per_hour?.toString() ?? '',
    reason: '',
  });
  const set = (k: keyof typeof f, v: string) => setF((x) => ({ ...x, [k]: v }));
  if (!s) return <><PageHead title="Limits" /><p className="hint">Limits are not available yet.</p></>;

  const personOverrides = d.users.filter((u) => !u.deleted_at && u.max_businesses != null);
  const bizOverrides = d.businesses.filter((b) => !b.deleted_at && b.max_staff != null);

  return (
    <>
      <PageHead title="Limits" sub="Overall defaults. Leave a box empty for no limit. A business or a person can have its own limit, which replaces the default for them." />
      <section className="panel" style={{ padding: 16 }}>
        <Form submitLabel="Save limits" onCancel={() => setF((x) => ({ ...x, reason: '' }))} onSubmit={async () => {
          for (const k of ['max_businesses_per_person', 'max_staff_per_business', 'register_attempts_per_hour'] as const) {
            if (!isWhole(f[k]) || f[k].trim() === '0') throw new Error('Limits must be whole numbers above 0, or empty for no limit.');
          }
          const t = Number(f.trial_days);
          if (!/^[0-9]+$/.test(f.trial_days.trim()) || t < 1 || t > 365) throw new Error('Free trial must be between 1 and 365 days.');
          if (f.reason.trim().length < 3) throw new Error('Give a short reason (at least 3 characters). It is kept in the audit trail.');
          await cmd('cmd_update_platform_settings', {
            p_patch: {
              max_businesses_per_person: num(f.max_businesses_per_person), max_staff_per_business: num(f.max_staff_per_business),
              trial_days: t, register_attempts_per_hour: num(f.register_attempts_per_hour),
            },
            p_reason: f.reason.trim(),
          });
          toast('Limits saved'); set('reason', ''); reload();
        }}>
          <Field label="Businesses one person can register (empty = no limit)">
            <input id="limBiz" inputMode="numeric" value={f.max_businesses_per_person} onChange={(e) => set('max_businesses_per_person', e.target.value)} placeholder="No limit" />
          </Field>
          <Field label="Users per business, not counting owners (empty = no limit)">
            <input id="limStaff" inputMode="numeric" value={f.max_staff_per_business} onChange={(e) => set('max_staff_per_business', e.target.value)} placeholder="No limit" />
          </Field>
          <Field label="Free trial for a new registration (days)">
            <input id="limTrial" inputMode="numeric" value={f.trial_days} onChange={(e) => set('trial_days', e.target.value)} />
          </Field>
          <Field label="Registration attempts per hour from one connection (empty = no limit)">
            <input id="limRate" inputMode="numeric" value={f.register_attempts_per_hour} onChange={(e) => set('register_attempts_per_hour', e.target.value)} placeholder="No limit" />
          </Field>
          <Field label="Reason for the change" full>
            <input id="limReason" value={f.reason} onChange={(e) => set('reason', e.target.value)} placeholder="Kept in the audit trail" />
          </Field>
          <p className="hint" style={{ gridColumn: '1 / -1' }}>
            Last changed {fmtDate(s.updated_at)}. You (the app owner) are not held to these limits when you add people or businesses yourself.
            Existing businesses and users are never removed when a limit is lowered; the limit applies to new ones.
          </p>
        </Form>
      </section>

      <section className="panel">
        <h3 style={{ padding: '12px 16px 0' }}>Own limits</h3>
        {personOverrides.length + bizOverrides.length === 0 ? <p className="hint" style={{ padding: '4px 16px 12px' }}>No business or person has its own limit. Set one from the business profile (Edit) or the Users page.</p> : (
          <div className="tablewrap"><table><thead><tr><th>For</th><th>Limit</th><th>Own limit</th><th>Default</th></tr></thead><tbody>
            {bizOverrides.map((b) => (
              <tr key={b.id}><td>{b.name}<span className="sub">Business #{b.business_no}</span></td><td>Users</td>
                <td className="num">{limitText(effectiveLimit(b.max_staff, s.max_staff_per_business))}</td><td className="num">{limitText(s.max_staff_per_business)}</td></tr>
            ))}
            {personOverrides.map((u) => (
              <tr key={u.id}><td>{u.name}<span className="sub">{u.email}</span></td><td>Businesses</td>
                <td className="num">{limitText(effectiveLimit(u.max_businesses, s.max_businesses_per_person))}</td><td className="num">{limitText(s.max_businesses_per_person)}</td></tr>
            ))}
          </tbody></table></div>
        )}
      </section>
    </>
  );
}
