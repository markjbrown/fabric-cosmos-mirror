import { pathToFileURL } from "node:url";
import { FirewallNetwork } from "./network.ts";
import { main } from "./workspace-identity.ts";

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  await main(new FirewallNetwork());
}
