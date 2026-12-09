export type EngineVersion = "Ren'Py 7.8.7" | "Ren'Py 8.6.2";
export type EngineOverride = "auto" | "renpy7" | "renpy8";
export type ArchiveKind = "7z" | "RAR" | "ZIP" | "Archive";

export interface ArchiveGroup {
  id: string;
  baseTitle: string;
  kind: ArchiveKind;
  primaryPath: string;
  volumePaths: string[];
  missingVolumeNames: string[];
  totalBytes: number;
  isDisguised: boolean;
  isExternal: boolean;
  isMultiVolume: boolean;
  formattedSize: string;
}

export interface GameEntry {
  id: string;
  title: string;
  customTitle: string | null;
  displayTitle: string;
  extractedRootPath: string;
  rootPath: string;
  gameDirPath: string;
  sourceLabel: string;
  sourceExists: boolean;
  isArchived: boolean;
  detectedEngine: EngineVersion;
  effectiveEngine: EngineVersion;
  effectiveEngineBadge: string;
  detectionReason: string;
  engineOverride: EngineOverride;
  iconDataUrl: string | null;
  hasSnapshot: boolean;
  gameBytes: number;
  saveBytes: number;
  formattedGameSize: string;
  formattedSaveSize: string;
  extractedAt: string;
  lastPlayedAt: string | null;
  launchCount: number;
}

export interface RemoteGameItem {
  id: string;
  title: string;
  engineRaw: string;
  gameBytes: number;
  hasSnapshot: boolean;
  hasIcon: boolean;
}

export interface OrphanSaveEntry {
  id: string;
  savePath: string;
  sizeBytes: number;
  modifiedAt: string;
  formattedSize: string;
}

export interface DiscoveredLANHost {
  id: string;
  name: string;
  urlString: string;
}

export interface ActiveSessionDto {
  gameId: string;
  gameTitle: string;
  engineVersion: EngineVersion;
  isMuted: boolean;
  isBossHidden: boolean;
}

export interface WiFiServerStatusDto {
  isRunning: boolean;
  serverUrl: string;
  activeUploadStatus: string | null;
}

export interface AppPreferences {
  savedPasswords: string[];
  privacyBlurOnInactive: boolean;
  appLockEnabled: boolean;
  fallbackPin: string;
  startGameMuted: boolean;
  showFloatingBall: boolean;
  hideGameTaskbarIcon: boolean;
  bossKeyEnabled: boolean;
  bossKeyShortcut: string;
  floatingBallRatioY: number;
  floatingBallDockedRight: boolean;
  stripRedundantShellOnExtract: boolean;
  customGamesLibraryPath: string | null;
  remoteServerUrl: string;
  remoteCacheLimitMb: number;
  ignoredSourcePaths: string[];
}

export interface AppSnapshotDto {
  games: GameEntry[];
  archivedGames: GameEntry[];
  allManagedEntries: GameEntry[];
  pendingArchives: ArchiveGroup[];
  orphanSaves: OrphanSaveEntry[];
  prefs: AppPreferences;
  currentGamesLibraryDir: string;
  importsDir: string;
  activeSession: ActiveSessionDto | null;
  wifiStatus: WiFiServerStatusDto;
  discoveredHosts: DiscoveredLANHost[];
  isExtracting: boolean;
  extractionProgress: number;
  extractionStatus: string;
}

export interface PasswordPromptEvent {
  group: ArchiveGroup;
  errorMessage: string | null;
}

export interface CleanupArchiveEvent {
  group: ArchiveGroup;
}

export interface FloatingBallStateDto {
  isExpanded: boolean;
  isDockedRight: boolean;
  isMuted: boolean;
  gameTitle: string;
}

export function formatByteSize(bytes: number): string {
  const KB = 1024;
  const MB = KB * 1024;
  const GB = MB * 1024;
  if (bytes >= GB) return `${(bytes / GB).toFixed(2)} GB`;
  if (bytes >= MB) return `${(bytes / MB).toFixed(1)} MB`;
  if (bytes >= KB) return `${Math.round(bytes / KB)} KB`;
  return `${bytes} B`;
}
