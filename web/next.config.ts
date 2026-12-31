import type { NextConfig } from "next";

const nextConfig: NextConfig = {
  // Shared captures are private links: keep them out of search results and out
  // of other sites' frames (a framed page could trick visitors into reporting).
  headers: async () => [
    {
      source: "/s/:path*",
      headers: [
        { key: "X-Robots-Tag", value: "noindex, nofollow" },
        { key: "Content-Security-Policy", value: "frame-ancestors 'none'" },
        { key: "Referrer-Policy", value: "no-referrer" },
      ],
    },
  ],
};

export default nextConfig;
