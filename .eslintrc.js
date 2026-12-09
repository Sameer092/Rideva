module.exports = {
  root: true,
  extends: ['expo'],
  ignorePatterns: ['node_modules/', 'ios/', 'android/', '.expo/', 'dist/', 'supabase/functions/', 'coverage/'],
  rules: {
    // Path aliases (@store, @utils …) are resolved by babel-plugin-module-resolver,
    // which eslint-plugin-import does not know about.
    'import/no-unresolved': 'off',
    // Cannot parse React Native's Flow sources and reports false errors.
    'import/namespace': 'off',
  },
  overrides: [
    {
      // plain .js modules use timers, fetch and typed arrays
      files: ['src/**/*.js'],
      env: { 'shared-node-browser': true, es2021: true },
      globals: { fetch: 'readonly' },
    },
    {
      files: ['**/__tests__/**', '**/*.test.js', 'jest.setup.js'],
      env: { jest: true },
    },
  ],
};
