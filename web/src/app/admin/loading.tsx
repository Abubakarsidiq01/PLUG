export default function LoadingAdmin() {
  return (
    <main className="container inspector-body inspector-loading">
      <p role="status">Loading classifier inspector…</p>
      <div className="inspector-placeholder" aria-hidden="true" />
    </main>
  );
}
