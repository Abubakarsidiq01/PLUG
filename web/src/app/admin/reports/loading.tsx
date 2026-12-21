export default function LoadingReports() {
  return (
    <main className="container inspector-body inspector-loading">
      <p role="status">Loading reports…</p>
      <div className="inspector-placeholder" aria-hidden="true" />
    </main>
  );
}
