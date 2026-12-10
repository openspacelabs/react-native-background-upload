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

export const NO_DEADLINE_EXPIRES_AT = 8_640_000_000_000_000;

const expiresAtWarning = (key: string): string =>
  `mutate: the descriptor of "${key}" sets expiresAt. expiresAt is deprecated and ignored: the library has no deadlines. To bound a request, call cancel(id). It leaves the types in the next major release.`;

export const DEFAULT_ENQUEUE_TIMEOUT_MS = 10_000;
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
const RETRY_KEYS = ['backoff', 'terminalHttp', 'transient'];
const BACKOFF_KEYS = ['baseMs', 'maxMs', 'jitter'];
const TERMINAL_HTTP_KEYS = ['exempt'];
const TRANSIENT_RULE_KEYS = ['status', 'bodyIncludes', 'maxRetries'];
const STANDARD_TABLE_STATUS: Record<number, string> = {
  401: 'parks as awaiting-auth',
  403: 'parks as awaiting-auth',
  408: 'retries without a cap',
  429: 'retries without a cap',
};
const ACCEPT_RULE_KEYS = ['status', 'bodyIncludes'];
const ANDROID_KEYS = ['noNotification'];

export type Settings = {
  enqueueTimeoutMs: number;
  maxVarsBytes: number;
  headers?: () => Record<string, string>;
  retry?: Partial<RetryPolicy>;
  onWarning?: (message: string, detail?: unknown) => void;
};

export const warnIfSlow = (
  promise: Promise<unknown>,
  ms: number,
  onSlow: () => void,
): void => {
  const timer = setTimeout(onSlow, ms);
  const clear = () => clearTimeout(timer);
  promise.then(clear, clear);
};

export type NativeDescriptor = Omit<RequestDescriptor, 'data'> & {
  dataJson?: string;
};

export type EnqueueEntry = {
  id: string;
  key: string;
  varsJson: string;
  descriptor: NativeDescriptor;
};

// eslint-disable-next-line @typescript-eslint/no-explicit-any
export type AnyDefinition = Definition<any, any>;

type RegistryDeps = {
  native: Pick<Spec, 'enqueue'>;
  definitions: Map<string, AnyDefinition>;
  getSettings: () => Settings;
  trackMutate: (id: string, pending: Promise<unknown>) => void;
  onDefine?: (key: string) => void;
  warn?: (message: string) => void;
};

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

const serializeData = (data: unknown): string => {
  const serialized = stringifyForNative(data, 'data');
  if (serialized === undefined) {
    throw new Error(
      `mutate: data must be a JSON-serializable value, got ${typeof data}`,
    );
  }
  return serialized;
};

export const utf8ByteLength = (s: string): number => {
  let bytes = 0;
  for (let i = 0; i < s.length; i++) {
    const code = s.charCodeAt(i);
    if (code < 0x80) {
      bytes += 1;
    } else if (code < 0x800) {
      bytes += 2;
    } else if (code >= 0xd800 && code <= 0xdbff) {
      bytes += 4;
      i++;
    } else {
      bytes += 3;
    }
  }
  return bytes;
};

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
};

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

export const validateDescriptor = (descriptor: unknown): NativeDescriptor => {
  if (!isPlainObject(descriptor)) {
    throw new Error('mutate: request() must return a descriptor object');
  }
  rejectUnknownKeys(descriptor, DESCRIPTOR_KEYS, 'descriptor');
  const d = descriptor as RequestDescriptor;
  const kinds = (['data', 'form', 'file'] as const).filter(
    (kind) => d[kind] !== undefined,
  );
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
  const { data, ...rest } = d;
  return data === undefined ? rest : { ...rest, dataJson: serializeData(data) };
};

export const createRegistry = ({
  native,
  definitions,
  getSettings,
  trackMutate,
  onDefine,
  warn = console.warn,
}: RegistryDeps): Registry => {
  let warnedExpiresAt = false;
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
      const pending = native.enqueue(entry);
      warnIfSlow(pending, settings.enqueueTimeoutMs, () =>
        warn(
          `mutate: native enqueue for "${key}" (id ${entry.id}) has not answered after ${settings.enqueueTimeoutMs} ms. mutate() keeps waiting for the answer, and outcomes for this id wait with it.`,
        ),
      );
      trackMutate(entry.id, pending);
      await pending;
      return { id: entry.id };
    };

    return { key, mutate } as RegistryDefined<V, T>;
  };

  return { define };
};
