import type {
  DefinedRequestRow,
  RequestRow,
  RequestsFilter,
  UploadClient,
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

const rows = client.useRequests();
assertEqual<typeof rows, readonly RequestRow[]>(true);
client.useRequests({ key: 'k', id: 'i', includeCancelled: true });
client.useRequestsWithProgress({ key: 'k' });
// @ts-expect-error unknown filter field
client.useRequests({ keys: ['k'] });
// @ts-expect-error includeCancelled is a boolean
client.useRequests({ includeCancelled: 'yes' });

// @ts-expect-error push does not exist on a readonly array
rows.push(rows[0]!);

expectType<readonly RequestRow[]>(client.getCachedRequests({ key: 'k' }));
const subscription = client.addRequestsListener((current) => {
  expectType<readonly RequestRow[]>(current);
});
subscription.remove();
const filter: RequestsFilter = { includeCancelled: false };
client.getCachedRequests(filter);

type CaptureVars = { captureId: string; index: number };
const capture = client.define({
  key: 'capture.upload',
  request: ({ captureId }: CaptureVars) => ({
    url: `https://api/captures/${captureId}`,
  }),
});
const captureRows = capture.useRequests();
assertEqual<typeof captureRows, readonly DefinedRequestRow<CaptureVars>[]>(
  true,
);
const first = captureRows[0];
if (first) {
  assertEqual<typeof first.vars, CaptureVars>(true);
  assertEqual<typeof first.state, RequestRow['state']>(true);
}
capture.useRequests({ id: 'x', includeCancelled: true });
capture.useRequestsWithProgress({ id: 'x' });
// @ts-expect-error the key is the definition's
capture.useRequests({ key: 'other' });

const parsed = client.define({
  key: 'note.add',
  request: (_vars: { noteId: string }) => ({ url: 'https://api/notes' }),
  response: (raw) => raw as { id: string },
});
expectType<readonly DefinedRequestRow<{ noteId: string }>[]>(
  parsed.useRequestsWithProgress(),
);

const ping = client.define({
  key: 'ping',
  request: () => ({ url: 'https://api/ping' }),
});
expectType<readonly DefinedRequestRow<null>[]>(ping.useRequests());
