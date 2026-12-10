import type {
  ConfigureOptions,
  ErrorKind,
  OutcomeError,
  RequestDescriptor,
} from '../types';

type Equal<A, B> = (<T>() => T extends A ? 1 : 2) extends <T>() => T extends B
  ? 1
  : 2
  ? true
  : false;
const assertEqual = <A, B>(
  _proof: Equal<A, B> extends true ? true : never,
) => {};

export const timed: RequestDescriptor = {
  url: 'https://api/x',
  data: {},
  expiresAt: Date.now() + 60_000,
};

export const options: ConfigureOptions = { lifetimeMs: 10 * 365 * 86_400_000 };

assertEqual<
  ErrorKind,
  'http' | 'network' | 'file' | 'expired' | 'truncated' | 'unknown'
>(true);

export const label = (error: OutcomeError): string => {
  switch (error.errorKind) {
    case 'http':
    case 'network':
    case 'file':
    case 'truncated':
    case 'unknown':
      return error.errorKind;
    case 'expired':
      return 'expired under an earlier version';
  }
};
