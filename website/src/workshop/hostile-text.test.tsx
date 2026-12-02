// Text anyone writes on GitHub (RichText) and the plan's notes (Markdown) against the shapes that break
// Markdown renderers: deep nesting, long runs of one character, and addresses that run code.
import { render } from '@testing-library/react';
import { describe, expect, it } from 'vitest';
import { CUTS } from '../../server/issues.mjs';
import { Markdown } from './Markdown';
import { inline, RichText, safeHref } from './RichText';

// One line four times the longest body the server hands out (CUTS.body). Work linear in its length takes milliseconds;
// work quadratic in it, as W2's run of "[" did, takes seconds.
function timed(make: (size: number) => string): number {
  const line = make(4 * CUTS.body);
  const started = performance.now();
  inline(line, 'line');
  return performance.now() - started;
}

const fill = (unit: string) => (size: number) => unit.repeat(Math.ceil(size / unit.length)).slice(0, size);

describe('hostile text', () => {
  const shapes: [string, (size: number) => string][] = [
    ['blockquotes nested on one line', fill('> ')],
    ['emphasis and strikethrough nested', fill('*_~')],
    ['a table of single cells', fill('|')],
    ['brackets then parentheses', (size) => '['.repeat(size / 2) + '('.repeat(size / 2)],
    ['labels and addresses that never close', fill('[a](https://x.test/(')],
    ['backticks that never pair', fill('`a')],
    ['bare addresses that end on punctuation', fill('https://.')],
    ['addresses opened inside labels', fill('[https://x.test/[')],
  ];
  for (const [name, make] of shapes) {
    it(`reads ${name} in linear time`, () => {
      const elapsed = timed(make);
      expect(elapsed, `${elapsed.toFixed(0)} ms`).toBeLessThan(500);
    });
  }

  it('reads blockquotes nested 5,000 deep, one per line, in the notes without running out of stack', () => {
    const text = Array.from({ length: 5000 }, (_, i) => `${'>'.repeat(i + 1)} x`).join('\n');
    expect(() => render(<Markdown text={text} />)).not.toThrow();
  });

  it('makes a link of no address that is not http or https, however it is spelled', () => {
    const hostile = [
      'javascript:alert(1)', 'JaVaScRiPt:alert(1)', 'java\tscript:alert(1)', 'java\nscript:alert(1)', ' javascript:alert(1)',
      '\u0000javascript:alert(1)', '&#x6a;avascript:alert(1)', 'vbscript:msgbox(1)', 'data:text/html,<script>alert(1)</script>',
      '//evil.test/x', '\\\\evil.test\\x', '/\\evil.test', 'file:///etc/passwd',
    ];
    for (const url of hostile) {
      expect(safeHref(url), url).toBeNull();
      for (const text of [url, `[x](${url})`, `[x](https://ok.test/)${url}`]) {
        const { container, unmount } = render(<RichText text={text} />);
        for (const link of container.querySelectorAll('a')) expect(link.getAttribute('href'), text).toMatch(/^https?:\/\//);
        expect(container.querySelector('script, iframe, object, embed'), text).toBeNull();
        unmount();
      }
      const { container, unmount } = render(<Markdown text={`[x](${url}) and <a href="${url}">y</a> <script>alert(1)</script>`} />);
      for (const link of container.querySelectorAll('a')) expect(link.getAttribute('href'), url).toMatch(/^https?:\/\//);
      expect(container.querySelector('script, iframe, object, embed'), url).toBeNull();
      unmount();
    }
  });

  it('keeps raw HTML in a comment as text', () => {
    const { container } = render(<RichText text={'<img src=x onerror=alert(1)> <a href="javascript:alert(1)">x</a> <!-- hidden -->'} />);
    expect(container.querySelector('img, a, script')).toBeNull();
    expect(container.textContent).toContain('<img src=x onerror=alert(1)>');
  });
});
