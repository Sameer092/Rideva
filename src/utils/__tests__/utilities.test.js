import { currency, trunc, getInitials, formatDistance, formatEta, relativeTime, ratingText } from '@utils/utilities';

describe('currency', () => {
  it('formats minor units as dollars', () => {
    expect(currency(1250)).toBe('$12.50');
    expect(currency(5)).toBe('$0.05');
  });
  it('treats missing amounts as zero', () => {
    expect(currency(null)).toBe('$0.00');
    expect(currency(undefined)).toBe('$0.00');
  });
});

describe('trunc', () => {
  it('leaves short text alone and cuts long text', () => {
    expect(trunc('abc', 5)).toBe('abc');
    expect(trunc('abcdefgh', 5)).toBe('abcde...');
    expect(trunc(null, 5)).toBe('');
  });
});

describe('getInitials', () => {
  it('uses the first letters of up to two words', () => {
    expect(getInitials('pat passenger')).toBe('PP');
    expect(getInitials('Ana Maria Lopez')).toBe('AM');
    expect(getInitials('Cher')).toBe('C');
  });
  it('falls back to ? without a name', () => {
    expect(getInitials('')).toBe('?');
    expect(getInitials(null)).toBe('?');
  });
});

describe('formatDistance', () => {
  it('switches from metres to kilometres at 1000 m', () => {
    expect(formatDistance(999)).toBe('999 m');
    expect(formatDistance(1000)).toBe('1.0 km');
    expect(formatDistance(12345)).toBe('12.3 km');
  });
  it('shows a dash when unknown, but 0 m for zero', () => {
    expect(formatDistance(null)).toBe('—');
    expect(formatDistance(0)).toBe('0 m');
  });
});

describe('formatEta', () => {
  it('rounds to minutes and never shows less than 1', () => {
    expect(formatEta(10)).toBe('1 min');
    expect(formatEta(150)).toBe('3 min');
    expect(formatEta(null)).toBe('—');
  });
});

describe('relativeTime', () => {
  const now = new Date('2026-06-01T12:00:00Z').getTime();
  beforeEach(() => jest.spyOn(Date, 'now').mockReturnValue(now));
  afterEach(() => jest.restoreAllMocks());

  it('describes recent times relatively', () => {
    expect(relativeTime('2026-06-01T11:59:40Z')).toBe('just now');
    expect(relativeTime('2026-06-01T11:15:00Z')).toBe('45m ago');
    expect(relativeTime('2026-06-01T07:00:00Z')).toBe('5h ago');
  });
  it('falls back to a date after a day', () => {
    expect(relativeTime('2026-05-20T12:00:00Z')).not.toMatch(/ago|just now/);
  });
});

describe('ratingText', () => {
  it('shows New for unrated users', () => {
    expect(ratingText(0, 0)).toBe('New');
    expect(ratingText(5, 0)).toBe('New');
    expect(ratingText(0)).toBe('New');
  });
  it('shows one decimal once rated', () => {
    expect(ratingText(4.25, 8)).toBe('4.3');
    expect(ratingText('4.00')).toBe('4.0');
  });
});
