// Names of the GitHub side: credentials, the Keychain service, defaults.

export const CREDENTIAL_NAMES = Object.freeze(['WORKSHOP_APP_ID', 'WORKSHOP_CLIENT_ID', 'WORKSHOP_CLIENT_SECRET', 'WORKSHOP_PRIVATE_KEY']);
export const KEYCHAIN_SERVICE = 'silo-workshop';
export const DEFAULT_ORG = 'amontlabs';
export const DEFAULT_API = 'https://api.github.com';

/** The permissions the App asks for and holds: the manifest's, the installation token's, and all doctor accepts. */
export const APP_PERMISSIONS = Object.freeze({ issues: 'write', metadata: 'read' });
