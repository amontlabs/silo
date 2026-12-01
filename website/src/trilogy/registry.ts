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
    duration: '1:01',
    durationSpoken: '1 minute 1 second',
    playLabel: 'Play first sight',
    audioSrc: '/audio/silo-teaser.m4a',
    nextId: 'overview',
    nextLabel: 'Watch product overview (5:11)',
  },
  overview: {
    id: 'overview',
    title: 'Product overview',
    duration: '5:11',
    durationSpoken: '5 minutes 11 seconds',
    playLabel: 'Play product overview',
    audioSrc: '/audio/silo-overview.m4a',
    nextId: 'architecture',
    nextLabel: 'Watch technical overview (5:05)',
  },
  architecture: {
    id: 'architecture',
    title: 'Technical overview',
    duration: '5:05',
    durationSpoken: '5 minutes 5 seconds',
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
