import { toEWKT, wkbHexToLatLng, toLatLng } from '@library/location';

// EWKB for SRID=4326;POINT(-122.4194 37.7749), little endian, as PostgREST returns geography.
function ewkbPoint(lng, lat, withSrid = true) {
  const buf = new ArrayBuffer(withSrid ? 25 : 21);
  const dv = new DataView(buf);
  dv.setUint8(0, 1);
  dv.setUint32(1, withSrid ? 0x20000001 : 1, true);
  let o = 5;
  if (withSrid) {
    dv.setUint32(5, 4326, true);
    o = 9;
  }
  dv.setFloat64(o, lng, true);
  dv.setFloat64(o + 8, lat, true);
  return Array.from(new Uint8Array(buf))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('')
    .toUpperCase();
}

describe('toEWKT', () => {
  it('writes longitude first', () => {
    expect(toEWKT({ latitude: 37.7749, longitude: -122.4194 })).toBe('SRID=4326;POINT(-122.4194 37.7749)');
  });
});

describe('wkbHexToLatLng', () => {
  it('decodes a point with an SRID', () => {
    expect(wkbHexToLatLng(ewkbPoint(-122.4194, 37.7749))).toEqual({ latitude: 37.7749, longitude: -122.4194 });
  });
  it('decodes a point without an SRID', () => {
    expect(wkbHexToLatLng(ewkbPoint(74.3587, 31.5204, false))).toEqual({ latitude: 31.5204, longitude: 74.3587 });
  });
  it('returns null for garbage', () => {
    expect(wkbHexToLatLng('zz')).toBeNull();
    expect(wkbHexToLatLng('')).toBeNull();
  });
});

describe('toLatLng', () => {
  it('accepts EWKB hex', () => {
    expect(toLatLng(ewkbPoint(-0.1276, 51.5072))).toEqual({ latitude: 51.5072, longitude: -0.1276 });
  });
  it('accepts GeoJSON', () => {
    expect(toLatLng({ type: 'Point', coordinates: [-0.1276, 51.5072] })).toEqual({ latitude: 51.5072, longitude: -0.1276 });
  });
  it('returns null for empty or unknown input', () => {
    expect(toLatLng(null)).toBeNull();
    expect(toLatLng('POINT(1 2)')).toBeNull();
    expect(toLatLng({})).toBeNull();
  });
});
