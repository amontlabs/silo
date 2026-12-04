/** The vote mark: an upward chevron drawn in the page's own stroke, never a glyph from a system font. */
export function UpMark() {
  return (
    <svg className="ws-up" viewBox="0 0 10 10" aria-hidden="true" focusable="false">
      <path d="M2 6.6 5 3.4l3 3.2" />
    </svg>
  );
}
