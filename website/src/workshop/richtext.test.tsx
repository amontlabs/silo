// Text written on GitHub by anyone (issue bodies, comments) goes through `inline`: it must stay fast on hostile text.
import { render } from '@testing-library/react';
import { describe, expect, it } from 'vitest';
import { CUTS } from '../../server/issues.mjs';
import { inline, RichText } from './RichText';

describe('RichText on hostile text', () => {
  it('reads a body and 100 comments of nothing but "[" in linear time', () => {
    // The largest texts the server hands out: a body cut at CUTS.body and 100 comments cut at CUTS.comment, each one
    // line, so that the whole of each is one call of `inline`. Linear work is a few milliseconds; work quadratic in a
    // line's length is over a second on a fast machine, and the page re-renders every open thread on each keystroke.
    const body = '['.repeat(CUTS.body);
    const comment = '['.repeat(CUTS.comment);
    const started = performance.now();
    inline(body, 'body');
    for (let i = 0; i < 100; i += 1) inline(comment, `c${i}`);
    const elapsed = performance.now() - started;
    expect(elapsed, `${elapsed.toFixed(0)} ms`).toBeLessThan(250);
  });

  it('a label holds no "[": the link is the innermost bracketed text before its address', () => {
    const { container } = render(<RichText text="[a [b](https://x.test/c) d" />);
    const links = container.querySelectorAll('a');
    expect([...links].map((link) => [link.textContent, link.getAttribute('href')])).toEqual([['b', 'https://x.test/c']]);
    expect(container.textContent).toBe('[a b d');
  });
});
