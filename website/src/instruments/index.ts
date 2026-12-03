import { extensionsScene } from './extensions';
import { primitivesScene } from './primitives';
import { mountInstruments } from './runtime';
import { shiftScene } from './shift';

/** Mounts every live instrument of the home page that has a host in root. */
export function mountHomeInstruments(root: ParentNode = document) {
  return mountInstruments(root, { shift: shiftScene, primitives: primitivesScene, extensions: extensionsScene });
}
