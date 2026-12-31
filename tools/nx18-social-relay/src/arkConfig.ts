// Must be imported BEFORE any `arktype` schema definition.
// Cloudflare Workers (`workerd`) prohibits dynamic `new Function()` / `eval()` at runtime;
// configuring `jitless: true` guarantees crash-free validation under strict Workers CSP.
import { configure } from "arktype/config";

configure({
  jitless: true,
});
