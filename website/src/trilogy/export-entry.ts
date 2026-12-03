import './trilogy.css';
import { TrilogyEngine } from './engine';
import { EXPORT_FILM_MODULES } from './registry';
import type { ExportFilmId, ThemeMode } from './types';

declare global {
  interface Window {
    __exportReady?: boolean;
    __exportDuration?: number;
    renderAt?: (t: number) => void;
  }
}

const params = new URLSearchParams(window.location.search);
const filmParam = params.get('film');
const filmId: ExportFilmId =
  filmParam === 'architecture' || filmParam === 'announcement' ? filmParam : 'overview';
const theme: ThemeMode = params.get('theme') === 'light' ? 'light' : 'dark';
const showSubs = params.get('nosubs') !== '1';

document.documentElement.dataset.theme = theme;

const host = document.getElementById('export-host')!;
const mod = EXPORT_FILM_MODULES[filmId];

async function boot() {
  if (document.fonts) {
    await document.fonts.ready;
  }
  const engine = new TrilogyEngine(host, { exportMode: true, showExportSubs: showSubs });
  engine.load(mod, 0);
  await engine.whenReady();

  window.renderAt = (t: number) => engine.renderAt(t);
  window.__exportDuration = Math.max(mod.timeline.totalDuration, mod.timeline.audioDuration);
  window.__exportReady = true;
}

void boot();
