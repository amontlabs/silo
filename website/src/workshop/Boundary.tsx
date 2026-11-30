import { Component } from 'react';
import type { ErrorInfo, ReactNode } from 'react';
import { buildPlan, featureBadge } from './plan';
import type { BuildData, Row } from './plan';

/** If the Workshop fails to render, the plan stays readable from the data built into the page. */
export class Boundary extends Component<{ data: BuildData; children: ReactNode }, { failed: boolean }> {
  state = { failed: false };

  static getDerivedStateFromError() {
    return { failed: true };
  }

  componentDidCatch(error: unknown, info: ErrorInfo) {
    console.error('Workshop failed to render', error, info.componentStack);
  }

  render() {
    if (!this.state.failed) return this.props.children;
    return <PlainPlan data={this.props.data} />;
  }
}

function plainState(row: Row): string {
  if (row.of === 'feature') return featureBadge(row);
  if (row.status === 'undecided') return 'open';
  return row.status;
}

function PlainList({ rows }: { rows: Row[] }) {
  return (
    <ul>
      {rows.map((row) => (
        <li key={row.key}>
          {row.name} <small>({row.of === 'decision' ? 'decision' : 'feature'}, {plainState(row)})</small>
        </li>
      ))}
    </ul>
  );
}

function PlainPlan({ data }: { data: BuildData }) {
  let plan: ReturnType<typeof buildPlan> | null = null;
  try {
    plan = buildPlan(data, null);
  } catch {
    plan = null;
  }
  const wholeDecisions = plan ? plan.decisions.filter((d) => d.part === null && d.status !== 'dropped' && d.status !== 'replaced') : [];
  return (
    <div className="ws ws-plain">
      <div className="ws-head">
        <h1 className="ws-h1">Workshop</h1>
        {plan ? (
          <p className="ws-hint">
            {plan.builtFeatures.length} / {plan.activeFeatures.length} features built · {plan.validatedCount} / {plan.guarantees.length} guarantees validated
          </p>
        ) : null}
      </div>
      {plan?.parts.map((group) => (
        <section key={group.part.id} aria-label={group.part.title}>
          <h2>{group.part.title}</h2>
          {group.features.length ? (
            <div>
              <h3>Features</h3>
              <PlainList rows={group.features} />
            </div>
          ) : null}
          {group.decisions.length ? (
            <div>
              <h3>Decisions</h3>
              <PlainList rows={group.decisions} />
            </div>
          ) : null}
        </section>
      ))}
      {wholeDecisions.length ? (
        <section aria-label="Whole product">
          <h2>Whole product</h2>
          <PlainList rows={wholeDecisions} />
        </section>
      ) : null}
    </div>
  );
}
