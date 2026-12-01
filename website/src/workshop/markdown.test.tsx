// Notes rendering as safe Markdown: headings, lists, inline code, code blocks, and http(s) links.
import { render, within } from '@testing-library/react';
import { describe, expect, it } from 'vitest';
import { Markdown, parseMarkdown, plainLinks } from './Markdown';

const SAMPLE_NOTES = [
  '## Notes',
  '',
  'The engine owns every computer. See [the design](https://example.com/design) and [a file](docs/x.md).',
  '',
  '## From the old code',
  '',
  '- It must restart cleanly.',
  '- Calls are `engine.call`',
  '  - one per verb',
  '',
  '1. First',
  '2. Second',
  '',
  '```',
  'silo engine start',
  '```',
].join('\n');

describe('Markdown', () => {
  it('renders headings, paragraphs, nested and ordered lists, code, and safe http links while stripping relative links', () => {
    const { container } = render(<Markdown text={SAMPLE_NOTES} />);
    const md = container.querySelector('.ws-md') as HTMLElement;
    expect(md).not.toBeNull();
    // Leading "## Notes" heading is stripped because the toggle already names it.
    expect(within(md).queryByRole('heading', { name: 'Notes' })).not.toBeInTheDocument();
    expect(within(md).getByRole('heading', { level: 4, name: 'From the old code' })).toBeInTheDocument();
    expect(within(md).getByText(/^The engine owns every computer\./)).toBeInTheDocument();
    const link = within(md).getByRole('link', { name: 'the design' });
    expect(link).toHaveAttribute('href', 'https://example.com/design');
    expect(link.getAttribute('rel')).toContain('noopener');
    expect(within(md).queryByRole('link', { name: 'a file' })).not.toBeInTheDocument();
    expect(md.textContent).toContain('a file');
    expect(md.innerHTML).not.toContain('docs/x.md');
    const lists = md.querySelectorAll(':scope > ul, :scope > ol');
    expect([...lists].map((list) => list.tagName)).toEqual(['UL', 'OL']);
    expect([...lists[0].querySelectorAll(':scope > li')].map((li) => li.firstChild?.textContent)).toEqual(['It must restart cleanly.', 'Calls are ']);
    expect(lists[0].querySelector('li > ul > li')).toHaveTextContent('one per verb');
    expect([...lists[1].querySelectorAll('li')].map((li) => li.textContent)).toEqual(['First', 'Second']);
    expect(lists[0].querySelector('code')).toHaveTextContent('engine.call');
    expect(md.querySelector('pre > code')?.textContent).toBe('silo engine start');
  });

  it('keeps one level of parentheses inside http or https URLs', () => {
    const notes = 'See [Fork](https://en.wikipedia.org/wiki/Fork_(software)) and [b](https://x.test/a_(b)_c), then (aside).';
    const { container } = render(<Markdown text={notes} />);
    const md = container.querySelector('.ws-md') as HTMLElement;
    expect(within(md).getByRole('link', { name: 'Fork' })).toHaveAttribute('href', 'https://en.wikipedia.org/wiki/Fork_(software)');
    expect(within(md).getByRole('link', { name: 'b' })).toHaveAttribute('href', 'https://x.test/a_(b)_c');
    expect(md.textContent).toBe('See Fork and b, then (aside).');
  });

  it('reads a heading with a long run of spaces inside it in linear time, less its closing #s', () => {
    const spaces = ' '.repeat(2000);
    const started = performance.now();
    const blocks = parseMarkdown(`# a${spaces}b ##`);
    expect(performance.now() - started).toBeLessThan(250);
    expect(blocks).toEqual([{ kind: 'heading', level: 1, text: `a${spaces}b` }]);
    expect(parseMarkdown('## Title ##   ')).toEqual([{ kind: 'heading', level: 2, text: 'Title' }]);
  });

  it('reads a heading or a list item whose spaces come before a line separator in linear time', () => {
    // "." does not match U+2028 and U+2029 while "\s" does: an expression ending in `\s+(.*)$` tries every split of the spaces.
    const spaces = ' '.repeat(50_000);
    for (const [line, kind] of [[`#${spaces}a b`, 'heading'], [`-${spaces}a b`, 'list']] as const) {
      const started = performance.now();
      const [block] = parseMarkdown(line);
      expect(performance.now() - started).toBeLessThan(250);
      expect(block.kind).toBe(kind);
    }
  });

  it('renders a list nested thousands deep without running out of stack: items deeper than 32 levels stay at the 32nd', () => {
    const text = Array.from({ length: 5000 }, (_, i) => `${' '.repeat(i)}- x${i}`).join('\n');
    let depth = 0;
    for (let blocks = parseMarkdown(text); blocks.length; depth += 1) {
      const list = blocks[0] as { items: { children: unknown[] }[] };
      blocks = list.items[list.items.length - 1].children as typeof blocks;
    }
    expect(depth).toBe(32);
    const { container } = render(<Markdown text={text} />);
    expect(container.querySelectorAll('li')).toHaveLength(5000);
  });

  it('takes a closing run of # off a heading only when a space comes before it, as CommonMark does', () => {
    const text = (line: string) => (parseMarkdown(line)[0] as { text: string }).text;
    expect(text('# C#')).toBe('C#');
    expect(text('## F# and C#')).toBe('F# and C#');
    expect(text('# C\\#')).toBe('C\\#');
    expect(text('# C #')).toBe('C');
    expect(text('# C ##   ')).toBe('C');
    expect(text('### ###')).toBe('');
    expect(text('### ')).toBe('');
    expect(text('# use `a #`')).toBe('use `a #`');
  });

  it('reads a line of "[" in linear time: a link\'s label holds no "[", so it is the innermost bracketed text', () => {
    const line = '['.repeat(20_000);
    const started = performance.now();
    expect(plainLinks(line)).toBe(line);
    expect(performance.now() - started).toBeLessThan(250);
    expect(plainLinks('[a [b](docs/x.md) c')).toBe('[a b c');
  });
});
