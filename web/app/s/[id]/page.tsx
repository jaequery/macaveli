import type { Metadata } from "next";
import { notFound } from "next/navigation";
import { cache } from "react";
import { MAX_IMAGE_BYTES, SITE_URL } from "@/lib/share/config";
import { getVisibleShare } from "@/lib/share/shares";
import { DownloadIcon } from "../../components/site";
import { CopyLink, Report, Video } from "./actions";
import { ShareHeader } from "./header";

type Props = { params: Promise<{ id: string }> };

export const dynamic = "force-dynamic";

const load = cache(getVisibleShare);

export async function generateMetadata({ params }: Props): Promise<Metadata> {
  const share = await load((await params).id);
  const robots = { index: false, follow: false };
  if (!share) return { title: "Link expired — Macaveli", robots };

  const title = share.kind === "screenshot" ? "Shared screenshot" : "Shared recording";
  const description = `Shared with Macaveli. This link expires ${formatDate(share.expiresAt)}.`;
  const url = `${SITE_URL}/s/${share.id}`;
  // A stable address that redirects to a fresh signed URL on every visit.
  const media = { url: `${url}/media`, type: share.contentType };
  const isVideo = share.contentType === "video/mp4";
  const hasPreview = !isVideo && share.size <= MAX_IMAGE_BYTES;
  return {
    title: `${title} — Macaveli`,
    description,
    robots,
    openGraph: {
      title,
      description,
      url,
      siteName: "Macaveli",
      type: "website",
      ...(isVideo && { videos: [media] }),
      ...(hasPreview && { images: [{ ...media, alt: title }] }),
    },
    twitter: { card: hasPreview ? "summary_large_image" : "summary", title, description },
  };
}

export default async function SharePage({ params }: Props) {
  const share = await load((await params).id);
  if (!share) notFound();
  const media = `/s/${share.id}/media`;

  return (
    <>
      <ShareHeader>
        <CopyLink />
        <a className="pill" href={`/s/${share.id}/download`}>
          <DownloadIcon />
          Download
        </a>
      </ShareHeader>
      <main id="main" className="share">
        <div className="share-media">
          {share.contentType === "video/mp4" ? <Video src={media} /> : <img src={media} alt={`Shared ${share.kind}`} />}
        </div>
        <div className="share-meta">
          <p>
            Shared {formatDate(share.createdAt)}. This link expires {formatDate(share.expiresAt)}.
          </p>
          <Report id={share.id} />
        </div>
      </main>
    </>
  );
}

function formatDate(iso: string): string {
  return new Date(iso).toLocaleDateString("en-US", { month: "short", day: "numeric", timeZone: "UTC" });
}
