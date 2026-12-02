import { architectureFilm } from './films/architecture';
import { overviewFilm } from './films/overview';
import { teaserFilm } from './films/teaser';
import type { FilmId, FilmModule } from './types';

export interface FilmCatalogEntry {
  id: FilmId;
  title: string;
  duration: string;
  durationSpoken: string;
  playLabel: string;
  audioSrc: string;
  nextId?: FilmId;
  nextLabel?: string;
}

export const FILMS: Record<FilmId, FilmCatalogEntry> = {
  teaser: {
    id: 'teaser',
    title: 'First sight',
    duration: '1:31',
    durationSpoken: '1 minute 31 seconds',
    playLabel: 'Play first sight',
    audioSrc: '/audio/silo-teaser.m4a',
    nextId: 'overview',
    nextLabel: 'Watch product overview (2:52)',
  },
  overview: {
    id: 'overview',
    title: 'Product overview',
    duration: '2:52',
    durationSpoken: '2 minutes 52 seconds',
    playLabel: 'Play product overview',
    audioSrc: '/audio/silo-overview.m4a',
    nextId: 'architecture',
    nextLabel: 'Watch technical overview (3:47)',
  },
  architecture: {
    id: 'architecture',
    title: 'Technical overview',
    duration: '3:47',
    durationSpoken: '3 minutes 47 seconds',
    playLabel: 'Play technical overview',
    audioSrc: '/audio/silo-architecture.m4a',
  },
};

export const FILM_ORDER: readonly FilmId[] = ['teaser', 'overview', 'architecture'];

export const FILM_MODULES: Record<FilmId, FilmModule> = {
  teaser: teaserFilm,
  overview: overviewFilm,
  architecture: architectureFilm,
};
