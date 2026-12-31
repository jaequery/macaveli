import { ShareHeader } from "./header";

export default function ShareNotFound() {
  return (
    <>
      <ShareHeader />
      <main id="main" className="share share-empty">
        <h1>This link has expired or was deleted</h1>
        <p>Shared files are removed after 30 days. Ask whoever sent it for a new link.</p>
        <a className="pill ghost" href="/">
          Go to Macaveli
        </a>
      </main>
    </>
  );
}
