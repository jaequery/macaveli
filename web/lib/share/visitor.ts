import { createHmac } from "node:crypto";
import { isIPv4, isIPv6 } from "node:net";
import { unavailable } from "./errors";
import { storageSecret } from "./storage";

// Vercel overwrites x-forwarded-for with the real client address, so visitors
// cannot forge it. Another host must give the same guarantee.
function clientNetwork(request: Request): string {
  const ip = request.headers.get("x-forwarded-for")?.split(",")[0].trim().toLowerCase() ?? "";
  const v4 = ip.replace(/^::ffff:(?=\d+\.)/, "");
  if (isIPv4(v4)) return v4;
  if (!isIPv6(ip) || ip.includes(".") || ip.includes("%")) throw unavailable();
  // One home can get a whole /56 of IPv6 addresses, so count that as one.
  const [left, right] = ip.split("::");
  const groups = left ? left.split(":") : [];
  if (right !== undefined) {
    const tail = right ? right.split(":") : [];
    while (groups.length + tail.length < 8) groups.push("0");
    groups.push(...tail);
  }
  const numbers = groups.slice(0, 4).map((group) => parseInt(group, 16));
  numbers[3] &= 0xff00;
  return numbers.map((number) => number.toString(16)).join(":");
}

/**
 * A keyed hash that stands in for the visitor's IP address, which is never
 * stored. It differs per `purpose`, so records cannot be linked to each other.
 */
export function visitorHash(request: Request, purpose: string): string {
  const key = createHmac("sha256", storageSecret()).update("macaveli/share/visitor/v1").digest();
  return createHmac("sha256", key).update(`${purpose}\n${clientNetwork(request)}`).digest("base64url");
}
