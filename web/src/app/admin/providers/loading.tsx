export default function LoadingProviders() {
  return (
    <main className="container inspector-body inspector-loading">
      <p role="status">Loading providers…</p>
      <div className="inspector-placeholder" aria-hidden="true" />
    </main>
  );
}
