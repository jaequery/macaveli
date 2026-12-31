"use client";

import { useEffect, useRef, useState } from "react";

export function CopyLink() {
  const [label, setLabel] = useState("Copy link");

  useEffect(() => {
    if (label === "Copy link") return;
    const timer = setTimeout(() => setLabel("Copy link"), 2000);
    return () => clearTimeout(timer);
  }, [label]);

  async function copy() {
    try {
      await navigator.clipboard.writeText(window.location.origin + window.location.pathname);
      setLabel("Copied");
    } catch {
      setLabel("Couldn’t copy");
    }
  }

  return (
    <button type="button" className="pill ghost share-copy" onClick={copy} aria-live="polite">
      {label}
    </button>
  );
}

// The signed URL behind `src` lasts an hour. If it runs out during a long
// recording, load a fresh one and carry on from the same spot.
const RELOAD_AFTER_MS = 5 * 60 * 1000;

export function Video({ src }: { src: string }) {
  const player = useRef<HTMLVideoElement>(null);
  const loadedAt = useRef(0); // 0 until it has loaded once.
  const [broken, setBroken] = useState(false);

  useEffect(() => {
    if (player.current?.error) setBroken(true); // Failed before React was listening.
  }, []);

  function resume(video: HTMLVideoElement) {
    // It never played, or a reload just failed: more reloads would not help.
    if (Date.now() - (loadedAt.current || Date.now()) < RELOAD_AFTER_MS) return setBroken(true);
    loadedAt.current = Date.now();
    const { currentTime } = video;
    video.addEventListener(
      "loadedmetadata",
      () => {
        video.currentTime = currentTime;
        video.play().catch(() => {});
      },
      { once: true },
    );
    video.load();
  }

  if (broken) return <p className="share-broken">This browser can&rsquo;t play this recording. Download it to watch.</p>;
  return (
    <video
      ref={player}
      src={src}
      controls
      playsInline
      preload="metadata"
      aria-label="Shared recording"
      onLoadedMetadata={() => (loadedAt.current = Date.now())}
      onError={(event) => resume(event.currentTarget)}
    />
  );
}

export function Report({ id }: { id: string }) {
  const [state, setState] = useState<"idle" | "confirm" | "sending" | "sent">("idle");
  const [error, setError] = useState("");

  async function send() {
    setState("sending");
    setError("");
    try {
      const response = await fetch(`/api/share/${id}/report`, { method: "POST" });
      if (response.ok) return setState("sent");
      const { message } = await response.json();
      setError(message);
    } catch {
      setError("The report could not be sent. Please try again.");
    }
    setState("confirm");
  }

  if (state === "sent") return <p role="status">Reported. Thank you.</p>;
  if (state === "idle") {
    return (
      <button type="button" onClick={() => setState("confirm")}>
        Report
      </button>
    );
  }
  return (
    <div className="share-report">
      <span role="status">{error || "Report this file as harmful?"}</span>
      <button type="button" onClick={send} disabled={state === "sending"} autoFocus>
        {state === "sending" ? "Sending…" : "Report"}
      </button>
      <button type="button" onClick={() => setState("idle")} disabled={state === "sending"}>
        Cancel
      </button>
    </div>
  );
}
