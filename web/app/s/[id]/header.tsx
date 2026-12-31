import { Logo } from "../../components/site";

export function ShareHeader({ children }: { children?: React.ReactNode }) {
  return (
    <header className="share-top">
      <a href="/" className="logo" aria-label="Macaveli home">
        <Logo />
        Macaveli
      </a>
      <div className="share-actions">{children}</div>
    </header>
  );
}
