"use client";

export default function ConsoleError({ reset }: { reset: () => void }) {
  return (
    <main className="container inspector-body">
      <h1 className="title1">The console couldn’t load</h1>
      <p role="alert">If you just submitted a change, check its status before submitting again.</p>
      <button type="button" className="console-sign-out" onClick={reset}>Reload this view</button>
    </main>
  );
}
