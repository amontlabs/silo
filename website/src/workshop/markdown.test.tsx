// Notes rendering as safe Markdown: headings, lists, inline code, code blocks, and http(s) links.
import { render, within } from '@testing-library/react';
import { describe, expect, it } from 'vitest';
import { Markdown } from './Markdown';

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
});
