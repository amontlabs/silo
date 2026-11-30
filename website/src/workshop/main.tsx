import { StrictMode } from 'react';
import data from 'virtual:workshop-data';
import { App } from './App';
import { Boundary } from './Boundary';
import { takeOver } from './takeover';
import { chunk } from './chunks';
import './workshop.css';

(window as Window & { __workshopData?: unknown }).__workshopData = data;

const build = __WORKSHOP_BUILD__;
const loadNotes = chunk(() => import('virtual:workshop-notes').then((module) => module.default), build);

function mount() {
  const root = document.getElementById('workshop-root');
  if (!root) return;
  const slot = document.getElementById('workshop-account');
  takeOver(root, slot, (
    <StrictMode>
      <Boundary data={data}>
        <App data={data} loadNotes={loadNotes} accountSlot={slot} />
      </Boundary>
    </StrictMode>
  ));
}

const params = new URLSearchParams(location.search);
if (import.meta.env.DEV && params.has('fixture')) {
  void import('./devFixture').then(({ installFixture }) => {
    installFixture(data, params);
    mount();
  });
} else mount();
