import { pathToFileURL } from "node:url";
import { NspNetwork } from "./network.ts";
import { main } from "./workspace-identity.ts";

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  await main(new NspNetwork("Enforced", false, false, "SecuredByPerimeter"));
}
