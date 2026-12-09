import * as Yup from 'yup';

export const PASSWORD_MIN = 8;

export const emailRule = Yup.string().trim().email('Enter a valid email').required('Required');

export const newPasswordRule = Yup.string()
  .min(PASSWORD_MIN, `Min ${PASSWORD_MIN} characters`)
  .max(72, 'Max 72 characters')
  .required('Required');

export const recoveryCodeRule = Yup.string()
  .trim()
  .matches(/^[0-9]{6,10}$/, 'Enter the code from the email')
  .required('Required');

export function safeImageUri(uri) {
  if (typeof uri !== 'string') return null;
  const value = uri.trim();
  return /^(https:\/\/|file:\/\/|content:\/\/|ph:\/\/)/i.test(value) ? value : null;
}

export function isExternalHttpsUrl(url) {
  return typeof url === 'string' && /^https:\/\/[^\s/]+/i.test(url);
}
