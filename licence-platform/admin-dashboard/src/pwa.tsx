import { useEffect, useState } from 'react';

// Install prompt (Chrome / Edge / Android) and online state for the installable app.
interface InstallEvent extends Event { prompt: () => Promise<void>; userChoice: Promise<{ outcome: 'accepted' | 'dismissed' }> }
let deferred: InstallEvent | null = null;
const subs = new Set<() => void>();
window.addEventListener('beforeinstallprompt', (e) => { e.preventDefault(); deferred = e as InstallEvent; subs.forEach((f) => f()); });
window.addEventListener('appinstalled', () => { deferred = null; subs.forEach((f) => f()); });

const standalone = () => window.matchMedia('(display-mode: standalone)').matches || (navigator as Navigator & { standalone?: boolean }).standalone === true;

/** null when the app cannot be installed from here (already installed, or the browser has no install prompt). */
export function useInstall(): (() => Promise<void>) | null {
  const [, bump] = useState(0);
  useEffect(() => { const f = () => bump((n) => n + 1); subs.add(f); return () => { subs.delete(f); }; }, []);
  if (!deferred || standalone()) return null;
  return async () => {
    const e = deferred; if (!e) return;
    await e.prompt();
    await e.userChoice.catch(() => undefined);
    deferred = null; subs.forEach((f) => f());
  };
}

export function useOnline() {
  const [on, setOn] = useState(navigator.onLine);
  useEffect(() => {
    const up = () => setOn(true), down = () => setOn(false);
    window.addEventListener('online', up); window.addEventListener('offline', down);
    return () => { window.removeEventListener('online', up); window.removeEventListener('offline', down); };
  }, []);
  return on;
}

/** Licence data is always live, so nothing can be shown or saved without a connection. */
export function OfflineNotice() {
  const online = useOnline();
  if (online) return null;
  return (
    <div className="offline-notice" role="alert">
      You are offline. Licence Desk needs the internet to show and save live data. It will carry on when you are back online.
    </div>
  );
}
