import type { Spec } from './NativeRNFileUploader';
import type {
  Defined,
  Definition,
  FormPart,
  Method,
  Part,
  RequestDescriptor,
  RetryPolicy,
  Vars,
} from './types';

/**
 * The `expiresAt` that every enqueue sends. The library sets no deadline,
 * and native ignores the field. The value is the largest valid `Date`.
 */
export const NO_DEADLINE_EXPIRES_AT = 8_640_000_000_000_000;

/** The deprecation warning for a descriptor that sets `expiresAt`. */
const expiresAtWarning = (key: string): string =>
  `mutate: the descriptor of "${key}" sets expiresAt. expiresAt is deprecated and ignored: the library has no deadlines. To bound a request, call cancel(id). It leaves the types in the next major release.`;

/**
 * How long mutate() waits for native enqueue() before it warns. mutate()
 * keeps waiting after the warning and settles only with native's answer.
 * Enqueue includes the time to stage a copy of a `file` body and of form
 * `path` parts, and it waits behind earlier enqueues, so a large file takes
 * longer.
 */
export const DEFAULT_ENQUEUE_TIMEOUT_MS = 10_000;
/**
 * Default `configure().maxVarsBytes`. `vars` are persisted natively next to
 * every entry. Only they are capped.
 */
export const MAX_VARS_BYTES = 1_048_576;

const METHODS: readonly Method[] = ['POST', 'PUT', 'PATCH', 'DELETE', 'GET'];

const DESCRIPTOR_KEYS = [
  'url',
  'method',
  'headers',
  'data',
  'form',
  'file',
  'parts',
  'accept',
  'expiresAt',
  'retry',
  'wifiOnly',
  'priority',
  'android',
];
const PART_KEYS = ['url', 'headers', 'range'];
const RANGE_KEYS = ['start', 'end'];
const FORM_PART_KEYS = ['name', 'contentType', 'string', 'path', 'fileName'];
const RETRY_KEYS = [
  'backoff',
  'terminalHttp',
  'transient',
  'transientContentTypes',
];
const BACKOFF_KEYS = ['baseMs', 'maxMs', 'jitter'];
const TERMINAL_HTTP_KEYS = ['exempt'];
const TRANSIENT_RULE_KEYS = ['status', 'bodyIncludes', 'maxRetries'];
// Statuses the standard table decides before any rule runs.
const STANDARD_TABLE_STATUS: Record<number, string> = {
  401: 'parks as awaiting-auth',
  403: 'parks as awaiting-auth',
  408: 'retries without a cap',
  429: 'retries without a cap',
};
const ACCEPT_RULE_KEYS = ['status', 'bodyIncludes'];
const ANDROID_KEYS = ['noNotification'];

/** The JS-side settings that `configure()` stores. */
export type Settings = {
  enqueueTimeoutMs: number;
  maxVarsBytes: number;
  headers?: () => Record<string, string>;
  retry?: Partial<RetryPolicy>;
  onWarning?: (message: string, detail?: unknown) => void;
};

/**
 * Calls `onSlow` one time when `promise` has not settled after `ms`. Does not
 * change how `promise` settles.
 */
export const warnIfSlow = (
  promise: Promise<unknown>,
  ms: number,
  onSlow: () => void,
): void => {
  const timer = setTimeout(onSlow, ms);
  const clear = () => clearTimeout(timer);
  promise.then(clear, clear);
};

/**
 * The descriptor as it crosses to native. `dataJson` is `JSON.stringify(data)`
 * and replaces `data`. It is absent for a bodiless request. `wifiOnly` crosses
 * only when the definition set it; absent means "follow setWifiOnly()".
 * `expiresAt` is always `NO_DEADLINE_EXPIRES_AT`, whatever the definition set.
 */
export type NativeDescriptor = Omit<RequestDescriptor, 'data'> & {
  dataJson?: string;
};

/**
 * What crosses to native `enqueue()`. `vars` and `data` cross as JSON
 * strings, because React Native on iOS drops object keys whose value is
 * null. Native parses them.
 */
export type EnqueueEntry = {
  id: string;
  key: string;
  varsJson: string;
  descriptor: NativeDescriptor;
};

// The registry stores definitions of every shape under one map. The generic
// parameters are enforced at define() and re-applied by the delivery layer.
// eslint-disable-next-line @typescript-eslint/no-explicit-any
export type AnyDefinition = Definition<any, any>;

type RegistryDeps = {
  native: Pick<Spec, 'enqueue'>;
  definitions: Map<string, AnyDefinition>;
  getSettings: () => Settings;
  /** Called with every enqueue promise, so delivery can wait for it. */
  trackMutate: (id: string, pending: Promise<unknown>) => void;
  /** Called after `define()` has registered `key`. */
  onDefine?: (key: string) => void;
  warn?: (message: string) => void;
};

/**
 * What the registry's define() builds: the key and mutate(). The client adds
 * the row hooks to make a full `Defined`.
 */
export type RegistryDefined<V extends Vars, T> = Pick<
  Defined<V, T>,
  'key' | 'mutate'
>;

export type Registry = {
  define: <V extends Vars, T>(
    definition: Definition<V, T>,
  ) => RegistryDefined<V, T>;
};

declare const __DEV__: boolean | undefined;
declare const process: { env?: { NODE_ENV?: string } } | undefined;

/** React Native sets `__DEV__`. Other hosts (Jest) fall back to NODE_ENV. */
export const isDev = (): boolean => {
  if (typeof __DEV__ === 'boolean') {
    return __DEV__;
  }
  return (
    typeof process === 'undefined' || process?.env?.NODE_ENV !== 'production'
  );
};

const isPlainObject = (value: unknown): value is Record<string, unknown> =>
  typeof value === 'object' && value !== null && !Array.isArray(value);

/**
 * `JSON.stringify` as native will run it. A throw (a cycle, a BigInt, a
 * `toJSON` that throws) becomes a `mutate:` error. The result is `undefined`
 * for a function, a symbol, or a `toJSON` that returns nothing.
 */
const stringifyForNative = (
  value: unknown,
  where: string,
): string | undefined => {
  try {
    return JSON.stringify(value);
  } catch (e) {
    const reason = e instanceof Error ? e.message : String(e);
    throw new Error(`mutate: ${where} is not JSON-serializable: ${reason}`);
  }
};

/**
 * TypeScript accepts any object as vars, so the runtime checks what native
 * will persist. Methods on a class instance are dropped, as JSON.stringify
 * drops them; a Date or a `toJSON` that yields a primitive is rejected.
 */
const serializeVars = (vars: unknown): string => {
  if (typeof vars !== 'object') {
    throw new Error(
      `mutate: vars must be an object, an array, or null, got ${typeof vars}`,
    );
  }
  const serialized = stringifyForNative(vars, 'vars');
  if (
    serialized === undefined ||
    (serialized !== 'null' &&
      !serialized.startsWith('{') &&
      !serialized.startsWith('['))
  ) {
    throw new Error(
      'mutate: vars must serialize to a JSON object, an array, or null',
    );
  }
  return serialized;
};

/** The JSON that native sends as the body. `null` is the JSON body `null`. */
const serializeData = (data: unknown): string => {
  const serialized = stringifyForNative(data, 'data');
  if (serialized === undefined) {
    throw new Error(
      `mutate: data must be a JSON-serializable value, got ${typeof data}`,
    );
  }
  return serialized;
};

/** UTF-8 length of a string that JSON.stringify produced. */
export const utf8ByteLength = (s: string): number => {
  let bytes = 0;
  for (let i = 0; i < s.length; i++) {
    const code = s.charCodeAt(i);
    if (code < 0x80) {
      bytes += 1;
    } else if (code < 0x800) {
      bytes += 2;
    } else if (code >= 0xd800 && code <= 0xdbff) {
      // A surrogate pair encodes one 4-byte code point.
      bytes += 4;
      i++;
    } else {
      bytes += 3;
    }
  }
  return bytes;
};

/** RFC 4122 version 4, from Math.random. Ids only need to be unique per app. */
export const uuidV4 = (): string =>
  'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, (c) => {
    const r = Math.floor(Math.random() * 16);
    const v = c === 'x' ? r : (r % 4) + 8;
    return v.toString(16);
  });

const editDistance = (a: string, b: string): number => {
  let prev = Array.from({ length: b.length + 1 }, (_, i) => i);
  for (let i = 1; i <= a.length; i++) {
    const row = [i];
    for (let j = 1; j <= b.length; j++) {
      const same = a[i - 1] === b[j - 1] ? 0 : 1;
      row[j] = Math.min(
        (prev[j] ?? 0) + 1,
        (row[j - 1] ?? 0) + 1,
        (prev[j - 1] ?? 0) + same,
      );
    }
    prev = row;
  }
  return prev[b.length] ?? 0;
};

// TypeScript does not check an inferred arrow return for excess properties,
// so `header:` in place of `headers:` compiles. Rejecting unknown keys here
// turns that silent drop into a mutate() rejection.
const rejectUnknownKeys = (
  value: Record<string, unknown>,
  known: readonly string[],
  where: string,
): void => {
  Object.keys(value).forEach((key) => {
    if (known.includes(key)) {
      return;
    }
    const guess = known.find(
      (candidate) =>
        editDistance(key.toLowerCase(), candidate.toLowerCase()) <= 2,
    );
    throw new Error(
      `mutate: unknown ${where} field "${key}".${
        guess ? ` Did you mean "${guess}"?` : ''
      }`,
    );
  });
};

// The parts must tile the file from byte 0. They must be sorted in ascending
// order, with no gaps and no overlaps. Each plan from chunkPlan obeys this by
// construction.
const validateParts = (parts: unknown): void => {
  if (!Array.isArray(parts) || parts.length === 0) {
    throw new Error('mutate: parts must be a non-empty array');
  }
  let expectedStart = 0;
  (parts as Part[]).forEach((part, i) => {
    if (!isPlainObject(part)) {
      throw new Error(`mutate: parts[${i}] must be an object`);
    }
    rejectUnknownKeys(part, PART_KEYS, `parts[${i}]`);
    const { url, headers, range } = part;
    if (typeof url !== 'string' || url.length === 0) {
      throw new Error(`mutate: parts[${i}].url must be a non-empty string`);
    }
    if (headers !== undefined && !isPlainObject(headers)) {
      throw new Error(
        `mutate: parts[${i}].headers must be a plain object when present`,
      );
    }
    if (!isPlainObject(range)) {
      throw new Error(`mutate: parts[${i}].range must be an object`);
    }
    rejectUnknownKeys(range, RANGE_KEYS, `parts[${i}].range`);
    if (
      !Number.isInteger(range.start) ||
      !Number.isInteger(range.end) ||
      range.start < 0 ||
      range.start >= range.end
    ) {
      throw new Error(
        `mutate: parts[${i}].range must satisfy 0 <= start < end, got ${JSON.stringify(
          range,
        )}`,
      );
    }
    if (range.start !== expectedStart) {
      throw new Error(
        i === 0
          ? `mutate: parts[0].range.start must be 0, got ${range.start}`
          : `mutate: parts must be sorted ascending and tile the file with no gaps or overlaps. parts[${i}].range.start is ${
              range.start
            } but parts[${i - 1}].range.end is ${expectedStart}`,
      );
    }
    expectedStart = range.end;
  });
};

const validateForm = (form: unknown): void => {
  if (!Array.isArray(form) || form.length === 0) {
    throw new Error('mutate: form must be a non-empty array');
  }
  (form as FormPart[]).forEach((part, i) => {
    if (!isPlainObject(part)) {
      throw new Error(`mutate: form[${i}] must be an object`);
    }
    rejectUnknownKeys(part, FORM_PART_KEYS, `form[${i}]`);
    if (typeof part.name !== 'string' || part.name.length === 0) {
      throw new Error(`mutate: form[${i}].name must be a non-empty string`);
    }
    if (typeof part.contentType !== 'string' || part.contentType.length === 0) {
      throw new Error(
        `mutate: form[${i}].contentType must be a non-empty string`,
      );
    }
    const hasString = typeof (part as { string?: unknown }).string === 'string';
    const hasPath = typeof (part as { path?: unknown }).path === 'string';
    if (hasString === hasPath) {
      throw new Error(
        `mutate: form[${i}] must set exactly one of string, path`,
      );
    }
  });
};

const requireObject = (
  value: unknown,
  where: string,
): Record<string, unknown> => {
  if (!isPlainObject(value)) {
    throw new Error(`mutate: ${where} must be a plain object`);
  }
  return value;
};

const validateRetry = (retry: unknown): void => {
  const r = requireObject(retry, 'retry');
  rejectUnknownKeys(r, RETRY_KEYS, 'retry');
  if (r.backoff !== undefined) {
    const backoff = requireObject(r.backoff, 'retry.backoff');
    rejectUnknownKeys(backoff, BACKOFF_KEYS, 'retry.backoff');
  }
  if (r.terminalHttp !== undefined) {
    const terminal = requireObject(r.terminalHttp, 'retry.terminalHttp');
    rejectUnknownKeys(terminal, TERMINAL_HTTP_KEYS, 'retry.terminalHttp');
    const { exempt } = terminal;
    if (
      !Array.isArray(exempt) ||
      !exempt.every((status) => typeof status === 'number')
    ) {
      throw new Error(
        'mutate: retry.terminalHttp.exempt must be an array of numbers',
      );
    }
  }
  if (r.transient !== undefined) {
    validateTransient(r.transient);
  }
  if (r.transientContentTypes !== undefined) {
    const types = r.transientContentTypes;
    if (
      !Array.isArray(types) ||
      !types.every((type) => typeof type === 'string' && type.length > 0)
    ) {
      throw new Error(
        'mutate: retry.transientContentTypes must be an array of non-empty strings',
      );
    }
  }
};

// A rule names one 4xx status. The status is checked here so a rule that
// could never fire (a 2xx, a 5xx, or a status the standard table decides
// first) fails at the call, not in silence.
const validateTransient = (transient: unknown): void => {
  if (!Array.isArray(transient)) {
    throw new Error('mutate: retry.transient must be an array');
  }
  transient.forEach((rule, i) => {
    const where = `retry.transient[${i}]`;
    const r = requireObject(rule, where);
    rejectUnknownKeys(r, TRANSIENT_RULE_KEYS, where);
    if (
      !Number.isInteger(r.status) ||
      (r.status as number) < 400 ||
      (r.status as number) > 499
    ) {
      throw new Error(`mutate: ${where}.status must be an integer from 400 to 499`);
    }
    const decidedFirst = STANDARD_TABLE_STATUS[r.status as number];
    if (decidedFirst !== undefined) {
      throw new Error(
        `mutate: ${where}.status ${r.status} ${decidedFirst} before any rule runs, so the rule can never fire`,
      );
    }
    if (
      r.bodyIncludes !== undefined &&
      (typeof r.bodyIncludes !== 'string' || r.bodyIncludes.length === 0)
    ) {
      throw new Error(`mutate: ${where}.bodyIncludes must be a non-empty string`);
    }
    if (
      r.maxRetries !== undefined &&
      (!Number.isInteger(r.maxRetries) || (r.maxRetries as number) < 1)
    ) {
      throw new Error(`mutate: ${where}.maxRetries must be a positive integer`);
    }
  });
};

/**
 * The retry shape check, for `mutate()` descriptors and `configure()`
 * defaults alike. Messages name the caller.
 */
export const validateRetryPolicy = (
  retry: unknown,
  where: 'mutate' | 'configure',
): void => {
  try {
    validateRetry(retry);
  } catch (error) {
    if (where === 'mutate' || !(error instanceof Error)) throw error;
    throw new Error(error.message.replace(/^mutate:/, 'configure:'));
  }
};

const validateAccept = (accept: unknown): void => {
  if (!Array.isArray(accept)) {
    throw new Error('mutate: accept must be an array');
  }
  accept.forEach((rule, i) => {
    const r = requireObject(rule, `accept[${i}]`);
    rejectUnknownKeys(r, ACCEPT_RULE_KEYS, `accept[${i}]`);
    if (typeof r.status !== 'number') {
      throw new Error(`mutate: accept[${i}].status must be a number`);
    }
    if (r.bodyIncludes !== undefined && typeof r.bodyIncludes !== 'string') {
      throw new Error(`mutate: accept[${i}].bodyIncludes must be a string`);
    }
  });
};

const validateAndroid = (android: unknown): void => {
  const a = requireObject(android, 'android');
  rejectUnknownKeys(a, ANDROID_KEYS, 'android');
  if (a.noNotification !== undefined && typeof a.noNotification !== 'boolean') {
    throw new Error('mutate: android.noNotification must be a boolean');
  }
};

/**
 * The descriptor's headers over the provider's. Names match without regard
 * to case, and the descriptor's spelling is the one kept.
 */
const mergeHeaders = (
  provided: Record<string, string>,
  own: Record<string, string> = {},
): Record<string, string> => {
  const overridden = new Set(
    Object.keys(own).map((name) => name.toLowerCase()),
  );
  const merged: Record<string, string> = {};
  Object.entries(provided).forEach(([name, value]) => {
    if (!overridden.has(name.toLowerCase())) {
      merged[name] = value;
    }
  });
  return { ...merged, ...own };
};

/**
 * Rejects a malformed descriptor before it crosses the bridge. Then native
 * never persists an entry that cannot run. Nested objects are checked for
 * unknown keys too, so a misspelled field cannot be dropped in silence.
 * Returns the descriptor in its bridge form, with `data` as `dataJson`.
 */
export const validateDescriptor = (descriptor: unknown): NativeDescriptor => {
  if (!isPlainObject(descriptor)) {
    throw new Error('mutate: request() must return a descriptor object');
  }
  rejectUnknownKeys(descriptor, DESCRIPTOR_KEYS, 'descriptor');
  const d = descriptor as RequestDescriptor;
  const kinds = (['data', 'form', 'file'] as const).filter(
    (kind) => d[kind] !== undefined,
  );
  // No body is valid: a GET, a DELETE, or a POST that carries its meaning in
  // the URL.
  if (kinds.length > 1) {
    throw new Error(
      `mutate: the descriptor must set at most one of data, form, file; got ${kinds.join(
        ', ',
      )}`,
    );
  }
  if (d.parts !== undefined && d.file === undefined) {
    throw new Error('mutate: parts requires file');
  }
  if (d.url === undefined) {
    if (d.parts === undefined) {
      throw new Error('mutate: url is required unless parts is set');
    }
  } else if (typeof d.url !== 'string' || d.url.length === 0) {
    throw new Error('mutate: url must be a non-empty string');
  }
  if (d.method !== undefined && !METHODS.includes(d.method)) {
    throw new Error(
      `mutate: method must be one of ${METHODS.join(', ')}, got ${String(
        d.method,
      )}`,
    );
  }
  // A DELETE may carry a body, because some APIs take one.
  if (d.method === 'GET' && kinds.length > 0) {
    throw new Error(
      `mutate: a GET request cannot have a body; got ${kinds.join(', ')}`,
    );
  }
  if (d.headers !== undefined && !isPlainObject(d.headers)) {
    throw new Error('mutate: headers must be a plain object when present');
  }
  if (d.file !== undefined && (typeof d.file !== 'string' || !d.file)) {
    throw new Error('mutate: file must be a non-empty path');
  }
  if (d.form !== undefined) {
    validateForm(d.form);
  }
  if (d.parts !== undefined) {
    validateParts(d.parts);
  }
  if (d.retry !== undefined) {
    validateRetry(d.retry);
  }
  if (d.accept !== undefined) {
    validateAccept(d.accept);
  }
  if (d.android !== undefined) {
    validateAndroid(d.android);
  }
  if (d.wifiOnly !== undefined && typeof d.wifiOnly !== 'boolean') {
    throw new Error('mutate: wifiOnly must be a boolean when present');
  }
  if (
    d.priority !== undefined &&
    d.priority !== 'high' &&
    d.priority !== 'normal'
  ) {
    throw new Error("mutate: priority must be 'high' or 'normal' when present");
  }
  // expiresAt is not checked: it is deprecated and ignored, and an ignored
  // value must never be the reason a request is refused. It stays in
  // DESCRIPTOR_KEYS, so a descriptor that sets it is accepted.
  const { data, ...rest } = d;
  return data === undefined ? rest : { ...rest, dataJson: serializeData(data) };
};

/**
 * Holds the definitions of one client and builds `define()`. Every `mutate()`
 * validates `vars` and the descriptor, merges the configured headers under the
 * descriptor's (names matched without regard to case), sets `expiresAt` to
 * `NO_DEADLINE_EXPIRES_AT`, hands the entry to native, and resolves with the
 * entry's own id.
 */
export const createRegistry = ({
  native,
  definitions,
  getSettings,
  trackMutate,
  onDefine,
  warn = console.warn,
}: RegistryDeps): Registry => {
  // The expiresAt deprecation warns one time per client.
  let warnedExpiresAt = false;
  // The overloads on Define keep the with-parser and without-parser shapes
  // apart for callers. The client applies them; one implementation serves
  // both.
  const define = <V extends Vars, T>(
    definition: Definition<V, T>,
  ): RegistryDefined<V, T> => {
    const { key } = definition;
    if (typeof key !== 'string' || key.length === 0) {
      throw new Error('define: key must be a non-empty string');
    }
    if (typeof definition.request !== 'function') {
      throw new Error(`define: "${key}" needs a request function`);
    }
    // Hot reload re-evaluates modules, so a duplicate key replaces instead of
    // throwing. The warning catches two modules that share a key by mistake.
    if (definitions.has(key) && isDev()) {
      warn(
        `define: "${key}" is already defined. The new definition replaces it.`,
      );
    }
    definitions.set(key, definition);
    onDefine?.(key);

    const mutate = async (
      input: V | undefined,
      options?: { id?: string },
    ): Promise<{ id: string }> => {
      // A no-vars definition calls mutate() with nothing; native stores null.
      const vars = (input === undefined ? null : input) as V;
      const settings = getSettings();
      const varsJson = serializeVars(vars);
      const bytes = utf8ByteLength(varsJson);
      if (bytes > settings.maxVarsBytes) {
        throw new Error(
          `mutate: vars for "${key}" is ${bytes} bytes; the limit is ${settings.maxVarsBytes} (configure().maxVarsBytes)`,
        );
      }
      if (options?.id !== undefined && !options.id) {
        throw new Error('mutate: id must be a non-empty string when given');
      }
      // The current definition under this key, so a replaced definition's
      // request() is the one that runs.
      const current = (definitions.get(key) ?? definition) as Definition<V, T>;
      const descriptor = validateDescriptor(current.request(vars));
      const provided = settings.headers?.() ?? {};
      if (!isPlainObject(provided)) {
        throw new Error('mutate: configure().headers() must return an object');
      }
      if (descriptor.expiresAt !== undefined && !warnedExpiresAt && isDev()) {
        warnedExpiresAt = true;
        warn(expiresAtWarning(key));
      }
      const entry: EnqueueEntry = {
        id: options?.id ?? uuidV4(),
        key,
        varsJson,
        descriptor: {
          ...descriptor,
          headers: mergeHeaders(provided, descriptor.headers),
          expiresAt: NO_DEADLINE_EXPIRES_AT,
        },
      };
      // mutate() settles only with native's answer. A late answer is not a
      // failure: native may store the entry after any wait, and a rejection
      // here would report a failure for a request that then uploads. So a
      // slow answer gets one warning, and mutate() keeps waiting. Delivery
      // for this id waits on the same promise, so no handler runs before the
      // caller has the id.
      const pending = native.enqueue(entry);
      warnIfSlow(pending, settings.enqueueTimeoutMs, () =>
        warn(
          `mutate: native enqueue for "${key}" (id ${entry.id}) has not answered after ${settings.enqueueTimeoutMs} ms. mutate() keeps waiting for the answer, and outcomes for this id wait with it.`,
        ),
      );
      trackMutate(entry.id, pending);
      // The JS id is the one the caller may have chosen and the one the
      // entry carries. Native's return value is not trusted for it.
      await pending;
      return { id: entry.id };
    };

    return { key, mutate } as RegistryDefined<V, T>;
  };

  return { define };
};
