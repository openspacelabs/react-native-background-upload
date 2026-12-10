export type ChunkPlanOptions = {
  min?: number;
  max?: number;
};

const DEFAULT_MIN = 8 * 2 ** 20;
const DEFAULT_MAX = 20 * 2 ** 20;

export const chunkPlan = (
  sizeBytes: number,
  opts: ChunkPlanOptions = {},
): Array<{ start: number; end: number }> => {
  const min = opts.min ?? DEFAULT_MIN;
  const max = opts.max ?? DEFAULT_MAX;
  if (!Number.isInteger(sizeBytes) || sizeBytes <= 0) {
    throw new Error(
      `chunkPlan: sizeBytes must be a positive integer, got ${sizeBytes}`,
    );
  }
  if (!Number.isInteger(min) || min < 1) {
    throw new Error(`chunkPlan: min must be a positive integer, got ${min}`);
  }
  if (!Number.isInteger(max) || max < min) {
    throw new Error(`chunkPlan: max must be an integer >= min, got ${max}`);
  }

  const ranges: Array<{ start: number; end: number }> = [];
  let start = 0;
  while (sizeBytes - start >= max) {
    ranges.push({ start, end: start + max });
    start += max;
  }
  const remainder = sizeBytes - start;
  if (remainder > 0) {
    const last = ranges[ranges.length - 1];
    if (remainder < min && last) {
      last.end = sizeBytes;
    } else {
      ranges.push({ start, end: sizeBytes });
    }
  }
  return ranges;
};
