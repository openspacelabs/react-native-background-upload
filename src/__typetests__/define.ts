import type {
  Diagnostic,
  Meta,
  OutcomeError,
  QueueOrphans,
  RawResponse,
  UploadClient,
  V9Leftovers,
} from '../types';

type Equal<A, B> = (<T>() => T extends A ? 1 : 2) extends <T>() => T extends B
  ? 1
  : 2
  ? true
  : false;
const expectType = <Expected>(_actual: Expected): void => {};
const assertEqual = <A, B>(
  _proof: Equal<A, B> extends true ? true : never,
) => {};

declare const client: UploadClient;

type AddCommentVars = {
  siteId: string;
  customFieldNoteId: string;
  comment: string;
};
type Comment = { id: string; text: string };

const addComment = client.define({
  key: 'comment.add',
  request: ({ siteId, customFieldNoteId, comment }: AddCommentVars) => ({
    url: `https://api/sites/${siteId}/notes/${customFieldNoteId}/comments`,
    data: { comment },
  }),
  response: (raw) => (raw as { content: Comment[] }).content,
  onSuccess: (content, vars, meta) => {
    expectType<Comment[]>(content);
    expectType<AddCommentVars>(vars);
    expectType<Meta>(meta);
    assertEqual<typeof content, Comment[]>(true);
    assertEqual<typeof vars, AddCommentVars>(true);
  },
  onError: (error, vars) => {
    expectType<OutcomeError>(error);
    expectType<AddCommentVars>(vars);
  },
});

void addComment.mutate({ siteId: 's', customFieldNoteId: 'n', comment: 'hi' });
void addComment.mutate(
  { siteId: 's', customFieldNoteId: 'n', comment: 'hi' },
  { id: 'local-1' },
);
expectType<Promise<{ id: string }>>(
  addComment.mutate({ siteId: 's', customFieldNoteId: 'n', comment: 'hi' }),
);
expectType<string>(addComment.key);

// @ts-expect-error siteId must be a string
void addComment.mutate({ siteId: 1, customFieldNoteId: 'n', comment: 'hi' });
// @ts-expect-error comment is required
void addComment.mutate({ siteId: 's', customFieldNoteId: 'n' });
void addComment.mutate({
  siteId: 's',
  customFieldNoteId: 'n',
  comment: 'hi',
  // @ts-expect-error unknown field
  extra: 1,
});

const putFile = client.define({
  key: 'file.put',
  request: ({ path, url }: { path: string; url: string }) => ({
    url,
    method: 'PUT',
    file: path,
  }),
  onSuccess: (_data) => {
    assertEqual<typeof _data, RawResponse>(true);
  },
});
void putFile.mutate({ path: '/tmp/a', url: 'https://x' });

client.define({
  key: 'bad.vars.primitive',
  // @ts-expect-error a string is not an object
  request: (_vars: string) => ({ url: 'https://x', data: null }),
});

client.define({
  key: 'bad.descriptor',
  // @ts-expect-error method must be one of the union
  request: (_vars: { a: string }) => ({
    url: 'https://x',
    data: 1,
    method: 'FETCH',
  }),
});

const ping = client.define({
  key: 'ping',
  request: (_vars: null) => ({ url: 'https://x', data: null }),
  response: () => 42 as const,
  onSuccess: (_data) => {
    assertEqual<typeof _data, 42>(true);
  },
});
void ping.mutate(null);

type Dto = { total: number };
client.define({
  key: 'annotated.no.parser',
  request: (_vars: { a: string }) => ({ url: 'https://x', data: null }),
  // @ts-expect-error onSuccess wants a Dto but there is no response parser
  onSuccess: (data: Dto) => {
    void data.total;
  },
});
declare const handleDto: (data: Dto, vars: { a: string }, meta: Meta) => void;
client.define({
  key: 'named.no.parser',
  request: (_vars: { a: string }) => ({ url: 'https://x', data: null }),
  // @ts-expect-error a named handler typed for a Dto also needs the parser
  onSuccess: handleDto,
});
client.define({
  key: 'named.with.parser',
  request: (_vars: { a: string }) => ({ url: 'https://x', data: null }),
  response: (raw) => raw as Dto,
  onSuccess: handleDto,
});
client.define({
  key: 'raw.annotated',
  request: (_vars: { a: string }) => ({ url: 'https://x', data: null }),
  onSuccess: (data: RawResponse) => {
    void data.bodyTruncated;
  },
});
const errorOnly = client.define({
  key: 'error.only',
  request: (_vars: { a: string }) => ({ url: 'https://x', data: null }),
  onError: (_error, _vars) => {
    assertEqual<typeof _vars, { a: string }>(true);
  },
});
void errorOnly.mutate({ a: 'x' });

declare const schema: { parse: (input: unknown) => Dto };
const parsed = client.define({
  key: 'zod',
  request: (_vars: { a: string }) => ({ url: 'https://x', data: null }),
  response: schema.parse,
  onSuccess: (_data) => {
    assertEqual<typeof _data, Dto>(true);
  },
});
void parsed.mutate({ a: 'x' });

const withVars = client.define({
  key: 'parser.vars',
  request: ({ siteId }: { siteId: string; page: number }) => ({
    url: `https://x/${siteId}`,
    data: null,
  }),
  response: (raw, vars) => {
    assertEqual<typeof vars, { siteId: string; page: number }>(true);
    return { page: vars.page, rows: raw as string[] };
  },
  onSuccess: (_data, _vars) => {
    assertEqual<typeof _data, { page: number; rows: string[] }>(true);
    assertEqual<typeof _vars, { siteId: string; page: number }>(true);
  },
});
void withVars.mutate({ siteId: 's', page: 1 });
client.define({
  key: 'parser.wrong.vars',
  request: (_vars: { a: string }) => ({ url: 'https://x', data: null }),
  // @ts-expect-error the parser's vars must match the request's
  response: (_raw: unknown, vars: { b: number }) => vars.b,
});

client.define({
  key: 'async.parser',
  request: (_vars: { a: string }) => ({ url: 'https://x', data: null }),
  response: async (raw) => raw as Dto,
  onSuccess: (_data) => {
    assertEqual<typeof _data, Promise<Dto>>(true);
  },
});

const noVars = client.define({
  key: 'no.vars',
  request: () => ({ url: 'https://x', data: null }),
  onSuccess: (_data, _vars) => {
    assertEqual<typeof _data, RawResponse>(true);
    assertEqual<typeof _vars, null>(true);
  },
});
void noVars.mutate();
void noVars.mutate(null);
void noVars.mutate(undefined, { id: 'fixed' });
// @ts-expect-error a no-vars definition takes no vars
void noVars.mutate('anything goes');
// @ts-expect-error a no-vars definition takes no vars
void noVars.mutate({ arbitrary: [1, 2, 3] });

interface InterfaceVars {
  siteId: string;
  title?: string | null;
}
const interfaceVars = client.define({
  key: 'interface.vars',
  request: (_vars: InterfaceVars) => ({ url: 'https://x', data: null }),
});
void interfaceVars.mutate({ siteId: 's' });
void interfaceVars.mutate({ siteId: 's', title: null });
const readonlyVars = client.define({
  key: 'readonly.vars',
  request: (_vars: { readonly ids: readonly string[] }) => ({
    url: 'https://x',
    data: null,
  }),
});
void readonlyVars.mutate({ ids: ['a'] });
interface UpsertDto {
  valuesToUpsert: Array<{ propertyKey: string; value?: object }>;
  title?: string | null;
}
type UpsertRequest = { readonly siteId: string; readonly body: UpsertDto };
const upsert = client.define({
  key: 'upsert.vars',
  request: ({ siteId, body }: UpsertRequest) => ({
    url: `https://x/${siteId}`,
    data: body,
  }),
  onSuccess: (_data, _vars) => {
    assertEqual<typeof _vars, UpsertRequest>(true);
  },
});
void upsert.mutate({
  siteId: 's',
  body: { valuesToUpsert: [{ propertyKey: 'k', value: { any: 1 } }] },
});
type NestedVars = { inner: { b: number }; ids: string[]; note?: string };
const nested = client.define({
  key: 'nested.vars',
  request: (_vars: NestedVars) => ({ url: 'https://x', data: null }),
});
void nested.mutate({ inner: { b: 1 }, ids: ['x'] });

declare const define: typeof client.define;
expectType<typeof client.define>(define);

client.addListener('attempt', (e) => {
  assertEqual<typeof e.outcome, 'completed' | 'error'>(true);
  // @ts-expect-error an attempt event carries no cancelReason
  void e.cancelReason;
});

void client.pause();
void client.pause({ keys: ['capture.upload'] });
void client.resume({});
// @ts-expect-error keys is a list of strings
void client.pause({ keys: 'capture.upload' });
// @ts-expect-error the scope field is keys, not key
void client.resume({ key: ['capture.upload'] });

client.define({
  key: 'wifi.only',
  request: (_vars: null) => ({ url: 'https://x', wifiOnly: true }),
});
client.define({
  key: 'wifi.only.bad',
  // @ts-expect-error wifiOnly is a boolean
  request: (_vars: null) => ({ url: 'https://x', wifiOnly: 'yes' }),
});

client.configure({});
client.configure({
  definitions: [addComment, noVars, interfaceVars, readonlyVars, upsert],
});
// @ts-expect-error a key alone is not a handle
client.configure({ definitions: [{ key: 'bare' }] });

client.configure({
  onWarning: (_message, _detail) => {
    assertEqual<typeof _message, string>(true);
    assertEqual<typeof _detail, unknown>(true);
  },
});
client.configure({ onWarning: (_message: string) => undefined });
// @ts-expect-error onWarning is a function
client.configure({ onWarning: 'console' });
// @ts-expect-error the message is a string
client.configure({ onWarning: (_message: number) => undefined });

declare const record: Diagnostic;
const v9 = record.data?.v9Leftovers;
assertEqual<typeof v9, V9Leftovers | undefined>(true);
if (v9) {
  expectType<number>(v9.legacyRows);
  expectType<number>(v9.legacyBytes);
  expectType<number>(v9.unownedUploads);
  expectType<number>(v9.unownedBytes);
  assertEqual<typeof v9.unownedIds, string[]>(true);
}
const orphaned = record.data?.orphans;
assertEqual<typeof orphaned, QueueOrphans | undefined>(true);
if (orphaned) {
  expectType<number>(orphaned.dirs);
  expectType<number>(orphaned.bytes);
  expectType<number>(orphaned.removedDirs);
  expectType<number>(orphaned.removedBytes);
}
assertEqual<NonNullable<typeof record.data>['entries'], unknown>(true);
const zero: Diagnostic = {
  at: 1,
  level: 'info',
  message: 'boot sweep',
  data: {
    v9Leftovers: {
      legacyRows: 0,
      legacyBytes: 0,
      unownedUploads: 0,
      unownedBytes: 0,
      unownedIds: [],
    },
    orphans: { dirs: 0, bytes: 0, removedDirs: 0, removedBytes: 0 },
  },
};
expectType<Diagnostic>(zero);
const partial: Diagnostic = {
  at: 1,
  level: 'info',
  message: 'boot sweep',
  // @ts-expect-error every count is required
  data: { v9Leftovers: { legacyRows: 0 } },
};
expectType<Diagnostic>(partial);
const partialOrphans: Diagnostic = {
  at: 1,
  level: 'info',
  message: 'boot sweep',
  // @ts-expect-error orphans needs dirs and bytes
  data: { orphans: { dirs: 0 } },
};
expectType<Diagnostic>(partialOrphans);
const orphansWithoutRemoved: Diagnostic = {
  at: 1,
  level: 'info',
  message: 'boot sweep',
  // @ts-expect-error orphans needs removedDirs and removedBytes
  data: { orphans: { dirs: 0, bytes: 0 } },
};
expectType<Diagnostic>(orphansWithoutRemoved);
const numericIds: Diagnostic = {
  at: 1,
  level: 'info',
  message: 'boot sweep',
  data: {
    v9Leftovers: {
      legacyRows: 0,
      legacyBytes: 0,
      unownedUploads: 1,
      unownedBytes: 0,
      // @ts-expect-error ids are strings
      unownedIds: [1],
    },
  },
};
expectType<Diagnostic>(numericIds);
