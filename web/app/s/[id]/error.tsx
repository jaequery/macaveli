"use client";

import { ShareHeader } from "./header";

export default function ShareUnavailable() {
  return (
    <>
      <ShareHeader />
      <main id="main" className="share share-empty">
        <h1>This link can&rsquo;t be opened right now</h1>
        <p>Something went wrong on our side. Please try again in a moment.</p>
        <button type="button" className="pill ghost" onClick={() => window.location.reload()}>
          Try again
        </button>
      </main>
    </>
  );
}
