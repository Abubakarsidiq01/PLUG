export default function LoadingRecovery() {
  return (
    <main className="container inspector-body inspector-loading">
      <p role="status">Checking for stalled requests…</p>
      <div className="inspector-placeholder" aria-hidden="true" />
    </main>
  );
}
