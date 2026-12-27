// Already pushed on feat/brushup-and-ui with a type outside the list; rewriting history is not an option.
const GRANDFATHERED = ['style(format): apply swiftformat and enforce SwiftFormat CI gate'];

export default {
  extends: ['@commitlint/config-conventional'],
  ignores: [(message) => GRANDFATHERED.includes(message.split('\n')[0])],
  rules: {
    'header-max-length': [2, 'always', 128],
    'type-enum': [
      2,
      'always',
      ['build', 'ui', 'ci', 'docs', 'feat', 'fix', 'perf', 'refactor', 'revert', 'format', 'test', 'chore'],
    ],
  },
};
