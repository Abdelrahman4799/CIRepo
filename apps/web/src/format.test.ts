import { describe, expect, it } from 'vitest';
import { formatBuildLabel } from './format';

describe('formatBuildLabel', () => {
  it('shows the build number and the short SHA', () => {
    expect(formatBuildLabel(42, 'abcdef1234567')).toBe('build 42 (abcdef1)');
  });
});
