import { useState } from 'react';
import { Badge, Empty, PageHead, toast } from '../ui';
import { Data, userName } from './data';
import { ApiKeyModal, useActions } from './modals';
import { fmtDate } from '../lib';

const ENDPOINT = `${import.meta.env.VITE_SUPABASE_URL}/functions/v1/record-payment`;

export function ApiKeysPage({ d, reload }: { d: Data; reload: () => void }) {
  const [adding, setAdding] = useState(false);
  const act = useActions(reload);
  return (
    <>
      <PageHead title="API keys" sub="Each app that reports payments gets its own key, so you can see who recorded what and switch one off without touching the others."
        action={<button className="btn" onClick={() => setAdding(true)}>Add an app</button>} />
      <section className="panel">
        <div style={{ padding: '12px 16px' }}>
          <p className="hint">Endpoint (POST). Send the key in an <code>x-api-key</code> header.</p>
          <p><code className="keybox" id="endpointUrl">{ENDPOINT}</code>{' '}
            <button className="btn ghost small" onClick={async () => { try { await navigator.clipboard.writeText(ENDPOINT); toast('Endpoint copied'); } catch { toast('Copy failed. Select the address and copy it by hand.'); } }}>Copy</button></p>
        </div>
        {d.apiClients.length === 0 ? <Empty title="No apps yet" hint="Add the first app to get a key." /> : (
          <div className="tablewrap"><table><thead><tr><th>App</th><th>Key starts with</th><th>Status</th><th>Added</th><th></th></tr></thead><tbody>
            {d.apiClients.map((c) => (
              <tr key={c.id}><td>{c.name}<span className="sub">by {userName(d, c.created_by)}</span></td><td className="num"><code>{c.key_prefix}...</code></td>
                <td><Badge tone={c.status === 'active' ? 'ok' : 'muted'}>{c.status === 'active' ? 'active' : 'switched off'}</Badge></td><td className="num">{fmtDate(c.created_at)}</td>
                <td className="right"><button className="btn ghost small" onClick={() => act.setClientStatus(c.id, c.status === 'active' ? 'inactive' : 'active', c.name)}>{c.status === 'active' ? 'Switch off' : 'Switch on'}</button></td></tr>
            ))}
          </tbody></table></div>
        )}
      </section>
      {adding && <ApiKeyModal onClose={() => setAdding(false)} onDone={() => { setAdding(false); reload(); }} />}
      {act.node}
    </>
  );
}
