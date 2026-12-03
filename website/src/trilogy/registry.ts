import { announcementFilm } from './films/announcement';
import { architectureFilm } from './films/architecture';
import { overviewFilm } from './films/overview';
import type { ExportFilmId, FilmId, FilmModule } from './types';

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
  overview: {
    id: 'overview',
    title: 'Product overview',
    duration: '2:41',
    durationSpoken: '2 minutes 41 seconds',
    playLabel: 'Play product overview',
    audioSrc: '/audio/silo-overview.m4a',
    nextId: 'architecture',
    nextLabel: 'Watch technical overview (4:21)',
  },
  architecture: {
    id: 'architecture',
    title: 'Technical overview',
    duration: '4:21',
    durationSpoken: '4 minutes 21 seconds',
    playLabel: 'Play technical overview',
    audioSrc: '/audio/silo-architecture.m4a',
  },
};

export const FILM_ORDER: readonly FilmId[] = ['overview', 'architecture'];

export const FILM_MODULES: Record<FilmId, FilmModule> = {
  overview: overviewFilm,
  architecture: architectureFilm,
};

export const EXPORT_FILM_MODULES: Record<ExportFilmId, FilmModule> = {
  overview: overviewFilm,
  architecture: architectureFilm,
  announcement: announcementFilm,
};
