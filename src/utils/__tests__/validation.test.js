import { newPasswordRule, recoveryCodeRule, emailRule, safeImageUri, isExternalHttpsUrl, PASSWORD_MIN } from '@utils/validation';

describe('password rule', () => {
  it('rejects short passwords and accepts long enough ones', () => {
    expect(newPasswordRule.isValidSync('a'.repeat(PASSWORD_MIN - 1))).toBe(false);
    expect(newPasswordRule.isValidSync('a'.repeat(PASSWORD_MIN))).toBe(true);
    expect(newPasswordRule.isValidSync('a'.repeat(73))).toBe(false);
  });
});

describe('recovery code rule', () => {
  it('accepts 6 to 10 digits only', () => {
    expect(recoveryCodeRule.isValidSync('123456')).toBe(true);
    expect(recoveryCodeRule.isValidSync(' 12345678 ')).toBe(true);
    expect(recoveryCodeRule.isValidSync('12345')).toBe(false);
    expect(recoveryCodeRule.isValidSync('12a456')).toBe(false);
    expect(recoveryCodeRule.isValidSync('')).toBe(false);
  });
});

describe('email rule', () => {
  it('validates shape', () => {
    expect(emailRule.isValidSync('pat@example.com')).toBe(true);
    expect(emailRule.isValidSync('pat@')).toBe(false);
  });
});

describe('safeImageUri', () => {
  it('allows https and local picker URIs', () => {
    expect(safeImageUri('https://x.supabase.co/storage/v1/object/public/avatars/a.jpg')).toBeTruthy();
    expect(safeImageUri('file:///var/mobile/tmp/a.jpg')).toBeTruthy();
    expect(safeImageUri('content://media/external/images/1')).toBeTruthy();
  });
  it('rejects plain http, script and data URLs and non-strings', () => {
    expect(safeImageUri('http://tracker.example/pixel.gif')).toBeNull();
    expect(safeImageUri('javascript:alert(1)')).toBeNull();
    expect(safeImageUri('data:image/svg+xml;base64,AAAA')).toBeNull();
    expect(safeImageUri(null)).toBeNull();
    expect(safeImageUri({})).toBeNull();
  });
});

describe('isExternalHttpsUrl', () => {
  it('only accepts https URLs with a host', () => {
    expect(isExternalHttpsUrl('https://www.openstreetmap.org/copyright')).toBe(true);
    expect(isExternalHttpsUrl('http://example.com')).toBe(false);
    expect(isExternalHttpsUrl('intent://evil')).toBe(false);
    expect(isExternalHttpsUrl('https://')).toBe(false);
    expect(isExternalHttpsUrl(undefined)).toBe(false);
  });
});
