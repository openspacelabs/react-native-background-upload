import { useMemo, useSyncExternalStore } from 'react';
import type {
  AddListener,
  ProgressEvent,
  RequestRow,
  RequestsFilter,
  RequestState,
  StateEvent,
} from './types';

type Listener = () => void;

const LIVE_STATES: readonly RequestState[] = [
  'queued',
  'running',
  'awaiting-auth',
  'paused',
];

export const MAX_FORGOTTEN = 256;

export const jsonEqual = (a: unknown, b: unknown): boolean => {
  if (a === b) {
    return true;
  }
  if (
    typeof a !== 'object' ||
    typeof b !== 'object' ||
    a === null ||
    b === null
  ) {
    return false;
  }
  const isArray = Array.isArray(a);
  if (isArray !== Array.isArray(b)) {
    return false;
  }
  if (isArray) {
    const left = a as unknown[];
    const right = b as unknown[];
    if (left.length !== right.length) {
      return false;
    }
    for (let i = 0; i < left.length; i++) {
      if (!jsonEqual(left[i], right[i])) {
        return false;
      }
    }
    return true;
  }
  const left = a as Record<string, unknown>;
  const right = b as Record<string, unknown>;
  let fields = 0;
  for (const k in left) {
    if (left[k] === undefined) {
      continue;
    }
    fields++;
    if (!jsonEqual(left[k], right[k])) {
      return false;
    }
  }
  for (const k in right) {
    if (right[k] !== undefined) {
      fields--;
    }
  }
  return fields === 0;
};

export const rowEqual = (a: RequestRow, b: RequestRow): boolean =>
  a === b ||
  (a.id === b.id &&
    a.state === b.state &&
    a.updatedAt === b.updatedAt &&
    a.attempts === b.attempts &&
    a.bytesSent === b.bytesSent &&
    a.totalBytes === b.totalBytes &&
    a.nextAttemptAt === b.nextAttemptAt &&
    a.key === b.key &&
    jsonEqual(a, b));

const sameItems = <T>(a: readonly T[], b: readonly T[]): boolean => {
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) {
      return false;
    }
  }
  return true;
};

export const matches = (row: RequestRow, filter: RequestsFilter): boolean =>
  (filter.includeCancelled === true || row.state !== 'cancelled') &&
  (filter.key === undefined || row.key === filter.key) &&
  (filter.id === undefined || row.id === filter.id);

const indexes = new WeakMap<
  readonly RequestRow[],
  ReadonlyMap<string, RequestRow>
>();

export const indexById = (
  rows: readonly RequestRow[],
): ReadonlyMap<string, RequestRow> => {
  let index = indexes.get(rows);
  if (!index) {
    const built = new Map<string, RequestRow>();
    for (const row of rows) {
      built.set(row.id, row);
    }
    indexes.set(rows, built);
    index = built;
  }
  return index;
};

const EMPTY: readonly RequestRow[] = [];

export const createSelector = (
  source: () => readonly RequestRow[],
  filter: RequestsFilter,
): (() => readonly RequestRow[]) => {
  let lastSource: readonly RequestRow[] | undefined;
  let lastResult: readonly RequestRow[] | undefined;
  if (filter.id !== undefined) {
    const { id } = filter;
    let lastRow: RequestRow | undefined;
    return () => {
      const rows = source();
      if (rows === lastSource && lastResult) {
        return lastResult;
      }
      lastSource = rows;
      const row = indexById(rows).get(id);
      const kept = row && matches(row, filter) ? row : undefined;
      if (!lastResult || kept !== lastRow) {
        lastRow = kept;
        lastResult = kept ? [kept] : EMPTY;
      }
      return lastResult;
    };
  }
  return () => {
    const rows = source();
    if (rows === lastSource && lastResult) {
      return lastResult;
    }
    const next = rows.filter((row) => matches(row, filter));
    lastSource = rows;
    if (!lastResult || !sameItems(next, lastResult)) {
      lastResult = next;
    }
    return lastResult;
  };
};

const shared = new WeakMap<
  () => readonly RequestRow[],
  Map<string, () => readonly RequestRow[]>
>();

export const sharedSelector = (
  source: () => readonly RequestRow[],
  filter: Omit<RequestsFilter, 'id'>,
): (() => readonly RequestRow[]) => {
  let bySource = shared.get(source);
  if (!bySource) {
    bySource = new Map();
    shared.set(source, bySource);
  }
  const includeCancelled = filter.includeCancelled === true;
  const name = `${includeCancelled ? 1 : 0}:${filter.key ?? ''}:${
    filter.key === undefined ? 0 : 1
  }`;
  let selector = bySource.get(name);
  if (!selector) {
    selector = createSelector(source, { key: filter.key, includeCancelled });
    bySource.set(name, selector);
  }
  return selector;
};

type RequestCacheDeps = {
  readNative: () => RequestRow[];
  addListener: AddListener;
  warn: (message: string, detail?: unknown) => void;
};

export type RequestCache = {
  rows: () => readonly RequestRow[];
  rowsWithProgress: () => readonly RequestRow[];
  subscribe: (listener: Listener) => () => void;
  subscribeWithProgress: (listener: Listener) => () => void;
  read: () => readonly RequestRow[];
  acked: (outcome: { id: string; kind: string }) => void;
  cancelled: (id: string) => void;
};

export const createRequestCache = ({
  readNative,
  addListener,
  warn,
}: RequestCacheDeps): RequestCache => {
  let rows: readonly RequestRow[] | undefined;
  let withProgress: readonly RequestRow[] | undefined;
  const progress = new Map<string, ProgressEvent>();
  const overlaid = new Map<
    string,
    { base: RequestRow; event: ProgressEvent; row: RequestRow }
  >();
  const rowListeners = new Set<Listener>();
  const progressListeners = new Set<Listener>();
  let stateSubscription: { remove: () => void } | undefined;
  let progressSubscription: { remove: () => void } | undefined;
  const forgotten = new Set<string>();

  const notify = (listeners: Set<Listener>): void => {
    listeners.forEach((listener) => listener());
  };

  const markForgotten = (id: string): void => {
    forgotten.delete(id);
    forgotten.add(id);
    if (forgotten.size > MAX_FORGOTTEN) {
      const oldest = forgotten.values().next();
      if (!oldest.done) {
        forgotten.delete(oldest.value);
      }
    }
  };

  const unforgetShown = (current: readonly RequestRow[]): void => {
    if (forgotten.size === 0) {
      return;
    }
    for (const row of current) {
      forgotten.delete(row.id);
    }
  };

  const forgetProgress = (id: string): boolean => {
    overlaid.delete(id);
    return progress.delete(id);
  };

  const commit = (next: readonly RequestRow[]): void => {
    if (next === rows) {
      return;
    }
    rows = next;
    withProgress = undefined;
    if (progress.size > 0) {
      const index = indexById(next);
      progress.forEach((_event, id) => {
        if (!index.has(id)) {
          forgetProgress(id);
        }
      });
    }
    notify(rowListeners);
    notify(progressListeners);
  };

  const readSafely = (): RequestRow[] | undefined => {
    try {
      const current = readNative();
      unforgetShown(current);
      return current;
    } catch (e) {
      warn(
        'requests: getRequests failed, so the cached rows were not checked against native',
        e,
      );
      return undefined;
    }
  };

  const reconcile = (
    cachedRows: readonly RequestRow[],
    current: RequestRow[],
  ): readonly RequestRow[] => {
    const cached = indexById(cachedRows);
    const next = current.map((row) => {
      const old = cached.get(row.id);
      return old && rowEqual(old, row) ? old : row;
    });
    return sameItems(next, cachedRows) ? cachedRows : next;
  };

  const refresh = (): void => {
    const current = readSafely();
    if (!rows) {
      rows = current ?? [];
      return;
    }
    if (current) {
      commit(reconcile(rows, current));
    }
  };

  const ensureRows = (): readonly RequestRow[] => {
    if (!rows) {
      refresh();
    }
    return rows ?? [];
  };

  const remove = (id: string): void => {
    forgetProgress(id);
    if (rows && indexById(rows).has(id)) {
      commit(rows.filter((row) => row.id !== id));
    }
  };

  const forget = (id: string): void => {
    markForgotten(id);
    remove(id);
  };

  const upsert = (row: RequestRow): void => {
    const hadProgress = forgetProgress(row.id);
    if (!rows) {
      return;
    }
    const cached = indexById(rows).get(row.id);
    if (!cached) {
      commit([...rows, row]);
      return;
    }
    if (rowEqual(cached, row)) {
      if (hadProgress) {
        withProgress = undefined;
        notify(progressListeners);
      }
      return;
    }
    commit(rows.map((other) => (other === cached ? row : other)));
  };

  const refreshId = (id: string): boolean => {
    const current = readSafely();
    if (!current) {
      return false;
    }
    const row = current.find((candidate) => candidate.id === id);
    if (row) {
      upsert(row);
    } else {
      forget(id);
    }
    return true;
  };

  const onState = (event: StateEvent): void => {
    if (!rows) {
      return;
    }
    if (event.reason === 'unhandled-key') {
      refreshId(event.id);
      return;
    }
    const held = indexById(rows).has(event.id);
    if (
      forgotten.has(event.id) ||
      (!held && !LIVE_STATES.includes(event.state))
    ) {
      if (refreshId(event.id)) {
        return;
      }
      if (!held && !LIVE_STATES.includes(event.state)) {
        return;
      }
    }
    upsert(event);
  };

  const onProgress = (event: ProgressEvent): void => {
    if (!rows || !indexById(rows).has(event.id)) {
      return;
    }
    progress.set(event.id, event);
    withProgress = undefined;
    notify(progressListeners);
  };

  const listening = (): boolean =>
    rowListeners.size + progressListeners.size > 0;

  const guarded =
    <E>(name: string, handle: (event: E) => void) =>
    (event: E): void => {
      try {
        handle(event);
      } catch (e) {
        warn(`requests: updating the rows from a ${name} event threw`, e);
      }
    };
  const onStateGuarded = guarded('state', onState);
  const onProgressGuarded = guarded('progress', onProgress);

  const start = (): void => {
    stateSubscription = addListener('state', onStateGuarded);
    refresh();
  };

  const stop = (): void => {
    stateSubscription?.remove();
    stateSubscription = undefined;
  };

  const startProgress = (): void => {
    progressSubscription = addListener('progress', onProgressGuarded);
  };

  const stopProgress = (): void => {
    progressSubscription?.remove();
    progressSubscription = undefined;
    progress.clear();
    overlaid.clear();
    withProgress = undefined;
  };

  const subscriber =
    (listeners: Set<Listener>) =>
    (listener: Listener): (() => void) => {
      const first = !listening();
      const firstProgress =
        listeners === progressListeners && listeners.size === 0;
      const entry = () => listener();
      listeners.add(entry);
      if (firstProgress) {
        startProgress();
      }
      if (first) {
        start();
      }
      return () => {
        if (!listeners.delete(entry)) {
          return;
        }
        if (listeners === progressListeners && listeners.size === 0) {
          stopProgress();
        }
        if (!listening()) {
          stop();
        }
      };
    };

  const rowsWithProgress = (): readonly RequestRow[] => {
    if (withProgress) {
      return withProgress;
    }
    const base = ensureRows();
    if (progress.size === 0) {
      withProgress = base;
      return base;
    }
    const next = base.map((row) => {
      const event = progress.get(row.id);
      if (!event) {
        return row;
      }
      const memo = overlaid.get(row.id);
      if (memo && memo.base === row && memo.event === event) {
        return memo.row;
      }
      const merged = {
        ...row,
        bytesSent: event.bytesSent,
        totalBytes: event.totalBytes,
      };
      overlaid.set(row.id, { base: row, event, row: merged });
      return merged;
    });
    withProgress = sameItems(next, base) ? base : next;
    return withProgress;
  };

  const dropWhenIdle = (): boolean => {
    if (listening()) {
      return false;
    }
    rows = undefined;
    withProgress = undefined;
    return true;
  };

  const acked = ({ id, kind }: { id: string; kind: string }): void => {
    const forgets = kind === 'completed' || kind === 'cancelled';
    if (dropWhenIdle()) {
      if (forgets) {
        markForgotten(id);
      }
      return;
    }
    const row = rows ? indexById(rows).get(id) : undefined;
    if (kind === 'error') {
      if (row && row.state !== 'error') {
        refreshId(id);
      }
      return;
    }
    if (!forgets) {
      return;
    }
    if (!row || row.state === kind) {
      forget(id);
      return;
    }
    refreshId(id);
  };

  const cancelled = (id: string): void => {
    if (dropWhenIdle()) {
      markForgotten(id);
      return;
    }
    const row = rows ? indexById(rows).get(id) : undefined;
    if (!row) {
      markForgotten(id);
      return;
    }
    if (row.state === 'cancelled' || LIVE_STATES.includes(row.state)) {
      refreshId(id);
    } else {
      forget(id);
    }
  };

  return {
    rows: ensureRows,
    rowsWithProgress,
    subscribe: subscriber(rowListeners),
    subscribeWithProgress: subscriber(progressListeners),
    read: () => {
      if (listening()) {
        return rows ?? [];
      }
      const current = readSafely();
      if (current) {
        rows = current;
        withProgress = undefined;
      }
      return rows ?? [];
    },
    acked,
    cancelled,
  };
};

export const useRequestRows = (
  subscribe: (listener: Listener) => () => void,
  source: () => readonly RequestRow[],
  filter: RequestsFilter | undefined,
): readonly RequestRow[] => {
  const key = filter?.key;
  const id = filter?.id;
  const includeCancelled = filter?.includeCancelled === true;
  const getSnapshot = useMemo(
    () =>
      id === undefined
        ? sharedSelector(source, { key, includeCancelled })
        : createSelector(source, { key, id, includeCancelled }),
    [source, key, id, includeCancelled],
  );
  return useSyncExternalStore(subscribe, getSnapshot);
};
