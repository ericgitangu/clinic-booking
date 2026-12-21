import type { MetadataRoute } from "next";
import { SITE } from "@/lib/site";

// Crawlers may read the public pages. The API, the admin area, sign-in and scheduled work are not content.
// A doctor page links every free time to its own details URL and every day to its own ?date= URL, so a
// crawler that follows them all renders hundreds of per-request pages a day. Only the doctor page itself
// (listed in the sitemap, canonical without ?date=) is content; the time and day variants are not.
export default function robots(): MetadataRoute.Robots {
  return {
    rules: {
      userAgent: "*",
      allow: "/",
      disallow: [
        "/api/",
        "/admin",
        "/auth",
        "/cron",
        "/appointments",
        "/book/*/details",
        "/book/*?",
      ],
    },
    sitemap: `${SITE.url}/sitemap.xml`,
  };
}
