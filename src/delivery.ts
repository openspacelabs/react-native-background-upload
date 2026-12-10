import type { EventSubscription } from 'react-native';
import type { Spec } from './NativeRNFileUploader';
import type { AnyDefinition } from './registry';
import type {
  Json,
  Meta,
  Method,
  Outcome,
  RawResponse,
  RequestState,
  StateEvent,
} from './types';

export type SettledEvent = {
  eventId: string;
  id: string;
  key: string;
  vars: Json;
  at: number;
  attempts: number;
  requestId?: string;
  deliveries?: number;
  state: RequestState;
  bytesSent?: number;
  totalBytes?: number;
  url: string;
  method: Method;
  partIndex?: number;
} & Outcome;

export const HANDLER_WARNING_MS = 30_000;

type DeliveryDeps = {
  native: Pick<Spec, 'getUnacknowledgedEvents' | 'ackEvents' | 'onSettled'>;
  lookup: (key: string) => AnyDefinition | undefined;
  emitState: (event: StateEvent) => void;
  onAcked?: (event: SettledEvent) => void;
  warn?: (message: string, detail?: unknown) => void;
  handlerWarningMs?: number;
};

export type Delivery = {
  start: () => void;
  trackMutate: (id: string, pending: Promise<unknown>) => void;
  release: (key: string) => void;
  forget: (id: string) => void;
};

const errorMessage = (e: unknown): string =>
  e instanceof Error ? e.message : String(e);

export const createDelivery = ({
  native,
  lookup,
  emitState,
  onAcked,
  warn = console.warn,
  handlerWarningMs = HANDLER_WARNING_MS,
}: DeliveryDeps): Delivery => {
  const seen = new Set<string>();
  const pendingMutates = new Map<string, Promise<void>>();
  const lanes = new Map<string, Promise<void>>();
  let subscription: EventSubscription | undefined;
  const buffer: SettledEvent[] = [];
  let live = false;
  const held = new Map<string, Map<string, SettledEvent>>();
  const released = new Map<string, SettledEvent[]>();

  const trackMutate = (id: string, pending: Promise<unknown>): void => {
    const settled = pending.then(
      () => undefined,
      () => undefined,
    );
    const prior = pendingMutates.get(id);
    const chain = prior ? prior.then(() => settled) : settled;
    pendingMutates.set(id, chain);
    void chain.then(() => {
      if (pendingMutates.get(id) === chain) {
        pendingMutates.delete(id);
      }
    });
  };

  const ack = async (event: SettledEvent): Promise<void> => {
    const { eventId } = event;
    try {
      await native.ackEvents([eventId]);
    } catch (e) {
      warn(`delivery: ackEvents failed for ${eventId}`, e);
      return;
    }
    try {
      onAcked?.(event);
    } catch (e) {
      warn(
        `delivery: updating the request rows after the ack of ${eventId} threw`,
        e,
      );
    }
  };

  const unhandledRow = (event: SettledEvent): StateEvent => ({
    id: event.id,
    key: event.key,
    vars: event.vars,
    state: event.state,
    bytesSent: event.bytesSent ?? 0,
    totalBytes: event.totalBytes ?? 0,
    attempts: event.attempts,
    updatedAt: event.at,
    reason: 'unhandled-key',
  });

  const invoke = async (
    event: SettledEvent,
    definition: AnyDefinition,
    meta: Meta,
  ): Promise<void> => {
    const { vars } = event;
    if (event.kind === 'error') {
      await definition.onError?.(event.error, vars, meta);
      return;
    }
    if (event.kind !== 'completed') {
      return;
    }
    const response: RawResponse = event.response ?? { bodyTruncated: false };
    if (!definition.response) {
      await definition.onSuccess?.(response, vars, meta);
      return;
    }
    if (response.bodyTruncated) {
      await definition.onError?.(
        {
          errorKind: 'truncated',
          message:
            'the response body exceeded the 1 MB cap, so it was not parsed',
          response,
        },
        vars,
        meta,
      );
      return;
    }
    let data: unknown;
    try {
      const parsed: unknown =
        response.body === undefined || response.body === ''
          ? undefined
          : JSON.parse(response.body);
      data = definition.response(parsed, vars);
    } catch (e) {
      await definition.onError?.(
        { errorKind: 'unknown', message: errorMessage(e) },
        vars,
        meta,
      );
      return;
    }
    await definition.onSuccess?.(data, vars, meta);
  };

  const runHandler = async (
    event: SettledEvent,
    definition: AnyDefinition,
  ): Promise<boolean> => {
    const meta: Meta = {
      id: event.id,
      key: event.key,
      at: event.at,
      attempts: event.attempts,
      requestId: event.requestId,
      deliveries:
        typeof event.deliveries === 'number' && event.deliveries >= 1
          ? event.deliveries
          : 1,
    };
    const timer = setTimeout(() => {
      warn(
        `delivery: the "${event.key}" handler for ${
          event.id
        } has not settled after ${
          handlerWarningMs / 1000
        } s. The outcome stays unacknowledged until it does.`,
      );
    }, handlerWarningMs);
    try {
      await invoke(event, definition, meta);
      return true;
    } catch (e) {
      warn(
        `delivery: the "${event.key}" handler for ${event.id} rejected. The outcome stays unacknowledged and redelivers at the next launch.`,
        e,
      );
      return false;
    } finally {
      clearTimeout(timer);
    }
  };

  const enqueueForId = (id: string, task: () => Promise<void>): void => {
    const prior = lanes.get(id) ?? Promise.resolve();
    const next = prior.then(task).catch((e) => {
      warn(`delivery: unexpected failure while delivering for ${id}`, e);
    });
    lanes.set(id, next);
    void next.then(() => {
      if (lanes.get(id) === next) {
        lanes.delete(id);
      }
    });
  };

  const waitForMutate = async (id: string): Promise<void> => {
    const pending = pendingMutates.get(id);
    if (!pending) {
      return;
    }
    await pending;
    await new Promise<void>((resolve) => setTimeout(resolve, 0));
  };

  const hold = (event: SettledEvent): void => {
    const forKey = held.get(event.key) ?? new Map<string, SettledEvent>();
    forKey.set(event.eventId, event);
    held.set(event.key, forKey);
  };

  const settle = async (event: SettledEvent): Promise<void> => {
    if (event.kind === 'cancelled') {
      await ack(event);
      return;
    }
    const definition = lookup(event.key);
    if (!definition) {
      warn(
        `delivery: no definition for key "${event.key}" (id ${event.id}). The outcome stays unacknowledged until define() registers the key, or until the next launch.`,
      );
      hold(event);
      emitState(unhandledRow(event));
      return;
    }
    if (await runHandler(event, definition)) {
      await ack(event);
    }
  };

  const takeReleased = (id: string): SettledEvent | undefined => {
    const queue = released.get(id);
    const next = queue?.shift();
    if (queue && queue.length === 0) {
      released.delete(id);
    }
    return next;
  };

  const drainReleased = async (id: string): Promise<void> => {
    for (
      let event = takeReleased(id);
      event !== undefined;
      event = takeReleased(id)
    ) {
      await waitForMutate(id);
      await settle(event);
    }
  };

  const route = async (event: SettledEvent): Promise<void> => {
    await waitForMutate(event.id);
    for (
      let next = takeReleased(event.id);
      next !== undefined;
      next = takeReleased(event.id)
    ) {
      await waitForMutate(event.id);
      await settle(next);
    }
    await settle(event);
  };

  const isWellFormed = (event: SettledEvent): boolean =>
    typeof event.key === 'string' &&
    typeof event.kind === 'string' &&
    typeof event.id === 'string';

  const deliver = (event: SettledEvent): void => {
    if (typeof event?.eventId !== 'string') {
      warn('delivery: dropped a settled event without an eventId', event);
      return;
    }
    if (seen.has(event.eventId)) {
      return;
    }
    seen.add(event.eventId);
    if (!isWellFormed(event)) {
      warn(
        `delivery: dropped a malformed settled event ${event.eventId}. It has no string key, kind and id.`,
        event,
      );
      return;
    }
    enqueueForId(event.id, () => route(event));
  };

  const start = (): void => {
    if (subscription) {
      return;
    }
    subscription = native.onSettled((raw) => {
      const event = raw as SettledEvent;
      if (live) {
        deliver(event);
      } else {
        buffer.push(event);
      }
    });
    void native
      .getUnacknowledgedEvents()
      .then(
        (events) => {
          (events as SettledEvent[]).forEach(deliver);
        },
        (e) => warn('delivery: getUnacknowledgedEvents failed', e),
      )
      .then(() => {
        live = true;
        buffer.splice(0).forEach(deliver);
      });
  };

  const release = (key: string): void => {
    const forKey = held.get(key);
    if (!forKey) {
      return;
    }
    held.delete(key);
    const ids = new Set<string>();
    forKey.forEach((event) => {
      const queue = released.get(event.id) ?? [];
      queue.push(event);
      released.set(event.id, queue);
      ids.add(event.id);
    });
    ids.forEach((id) => enqueueForId(id, () => drainReleased(id)));
  };

  const forget = (id: string): void => {
    released.delete(id);
    held.forEach((forKey, key) => {
      forKey.forEach((event, eventId) => {
        if (event.id === id) {
          forKey.delete(eventId);
        }
      });
      if (forKey.size === 0) {
        held.delete(key);
      }
    });
  };

  return { start, trackMutate, release, forget };
};
