"use client";

export default function ConsoleError({ reset }: { reset: () => void }) {
  return (
    <main className="notice-page">
      <div className="container">
        <div className="card notice-card">
          <h1 className="title1">The console couldn’t load</h1>
          <p role="alert">If you just submitted a change, check its status before submitting again.</p>
          <p className="notice-actions">
            <button type="button" className="button button-primary" onClick={reset}>Reload this view</button>
          </p>
        </div>
      </div>
    </main>
  );
}
