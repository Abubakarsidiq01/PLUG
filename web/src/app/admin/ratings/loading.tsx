export default function LoadingRatings() {
  return (
    <main className="container inspector-body inspector-loading">
      <p role="status">Loading ratings…</p>
      <div className="inspector-placeholder" aria-hidden="true" />
    </main>
  );
}
